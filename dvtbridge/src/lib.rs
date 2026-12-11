use std::ffi::CStr;
use std::net::IpAddr;
use std::os::raw::c_char;
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

use idevice::heartbeat::HeartbeatClient;
use idevice::lockdown::LockdownClient;
use idevice::pairing_file::PairingFile;
use idevice::provider::TcpProvider;
use idevice::rsd::RsdHandshake;
use idevice::services::core_device_proxy::CoreDeviceProxy;
use idevice::services::dvt::location_simulation::LocationSimulationClient;
use idevice::services::dvt::remote_server::RemoteServerClient;
use idevice::{IdeviceService, RsdService};
use tokio::runtime::Runtime;
use tokio::sync::{mpsc, oneshot};

const DEFAULT_LOOPBACK_IP: &str = "10.7.0.1";
const CLIENT_LABEL: &str = "LocationSpoofer";
const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);
const RPC_TIMEOUT: Duration = Duration::from_secs(10);

enum BridgeCommand {
    SimulateLocation {
        latitude: f64,
        longitude: f64,
        reply: oneshot::Sender<Result<(), String>>,
    },
    StopLocation {
        reply: oneshot::Sender<Result<(), String>>,
    },
    Disconnect {
        reply: oneshot::Sender<()>,
    },
}

struct SessionHandle {
    cmd_tx: mpsc::UnboundedSender<BridgeCommand>,
}

struct AbortOnDrop(tokio::task::JoinHandle<()>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

static RUNTIME: OnceLock<Runtime> = OnceLock::new();
static SESSION: OnceLock<Mutex<Option<SessionHandle>>> = OnceLock::new();

fn runtime() -> Result<&'static Runtime, String> {
    if let Some(rt) = RUNTIME.get() {
        return Ok(rt);
    }
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .map_err(|e| format!("Failed to initialize Tokio runtime: {e}"))?;
    let _ = RUNTIME.set(rt);
    Ok(RUNTIME.get().expect("Tokio runtime initialized"))
}

fn session_slot() -> &'static Mutex<Option<SessionHandle>> {
    SESSION.get_or_init(|| Mutex::new(None))
}

unsafe fn write_error(err_buf: *mut c_char, err_buf_len: usize, msg: &str) {
    if err_buf.is_null() || err_buf_len == 0 {
        return;
    }
    let bytes = msg.as_bytes();
    let copy_len = bytes.len().min(err_buf_len.saturating_sub(1));
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), err_buf as *mut u8, copy_len);
    *err_buf.add(copy_len) = 0;
}

unsafe fn parse_cstr(ptr: *const c_char, field: &str) -> Result<String, String> {
    if ptr.is_null() {
        return Err(format!("Null pointer passed for {field}"));
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map(|s| s.to_owned())
        .map_err(|e| format!("Invalid UTF-8 for {field}: {e}"))
}

fn disconnect_existing(rt: &Runtime) {
    let existing = {
        let mut guard = session_slot()
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        guard.take()
    };

    if let Some(handle) = existing {
        let (tx, rx) = oneshot::channel();
        if handle
            .cmd_tx
            .send(BridgeCommand::Disconnect { reply: tx })
            .is_ok()
        {
            let _ = rt.block_on(async {
                let _ = tokio::time::timeout(Duration::from_secs(2), rx).await;
            });
        }
    }
}

async fn run_session_task(
    pairing_path: String,
    loopback_ip: IpAddr,
    fallback_rsd_port: u16,
    ready_tx: oneshot::Sender<Result<(), String>>,
    mut cmd_rx: mpsc::UnboundedReceiver<BridgeCommand>,
) {
    let pairing_bytes = match std::fs::read(&pairing_path) {
        Ok(bytes) => bytes,
        Err(e) => {
            let _ = ready_tx.send(Err(format!(
                "Failed to read pairing record at {pairing_path}: {e}"
            )));
            return;
        }
    };

    let pairing_file = match PairingFile::from_bytes(&pairing_bytes) {
        Ok(pf) => pf,
        Err(e) => {
            let _ = ready_tx.send(Err(format!("Failed to parse pair_record.plist: {e}")));
            return;
        }
    };

    let provider = TcpProvider {
        addr: loopback_ip,
        scope_id: Default::default(),
        pairing_file,
        label: CLIENT_LABEL.to_string(),
    };

    // 0. Quick raw TCP reachability probe to lockdownd (port 62078) so exact OS errors are surfaced.
    let tcp_probe_status = match tokio::time::timeout(
        Duration::from_secs(5),
        tokio::net::TcpStream::connect((loopback_ip, 62078)),
    )
    .await
    {
        Ok(Ok(stream)) => {
            drop(stream);
            format!("TCP {loopback_ip}:62078 ok")
        }
        Ok(Err(e)) => format!("TCP {loopback_ip}:62078 failed: {e:?}"),
        Err(_) => format!("TCP {loopback_ip}:62078 timed out after 5s"),
    };

    // Stage 1: Connect to lockdownd over the external loopback tunnel.
    let mut lockdown = match LockdownClient::connect(&provider).await {
        Ok(lc) => lc,
        Err(e) => {
            let _ = ready_tx.send(Err(format!(
                "[Stage 1: LockdownClient::connect] failed on {loopback_ip} [{tcp_probe_status}]: {e:?}"
            )));
            return;
        }
    };

    // Stage 2: Authenticate lockdown session with pair_record.plist (TLS handshake).
    if let Err(e) = lockdown.start_session(&provider.pairing_file).await {
        let _ = ready_tx.send(Err(format!(
            "[Stage 2: lockdown.start_session] failed on {loopback_ip} [{tcp_probe_status}]: {e:?}"
        )));
        return;
    }
    drop(lockdown);

    // Stage 3: Establish a Heartbeat (Marco/Polo) session and complete one exchange before proceeding.
    let mut heartbeat = match HeartbeatClient::connect(&provider).await {
        Ok(hb) => hb,
        Err(e) => {
            let _ = ready_tx.send(Err(format!(
                "[Stage 3: HeartbeatClient::connect] failed on {loopback_ip} [{tcp_probe_status}]: {e:?}"
            )));
            return;
        }
    };

    if let Err(e) = heartbeat.get_marco(5).await {
        let _ = ready_tx.send(Err(format!(
            "[Stage 3: HeartbeatClient::get_marco(5)] failed on {loopback_ip} [{tcp_probe_status}]: {e:?}"
        )));
        return;
    }

    if let Err(e) = heartbeat.send_polo().await {
        let _ = ready_tx.send(Err(format!(
            "[Stage 3: HeartbeatClient::send_polo] failed on {loopback_ip} [{tcp_probe_status}]: {e:?}"
        )));
        return;
    }

    let _heartbeat_guard = AbortOnDrop(tokio::spawn(async move {
        loop {
            match heartbeat.get_marco(60).await {
                Ok(_) => {
                    if heartbeat.send_polo().await.is_err() {
                        break;
                    }
                }
                Err(_) => break,
            }
        }
    }));

    // Stage 4: Connect to CoreDeviceProxy over the external local loopback tunnel (e.g. LocalDevVPN).
    let proxy = match CoreDeviceProxy::connect(&provider).await {
        Ok(p) => p,
        Err(e) => {
            let _ = ready_tx.send(Err(format!(
                "[Stage 4: CoreDeviceProxy::connect] failed on {loopback_ip} [{tcp_probe_status}]: {e:?}"
            )));
            return;
        }
    };

    let server_rsd_port = proxy.tunnel_info().server_rsd_port;
    let effective_rsd_port = if server_rsd_port != 0 {
        server_rsd_port
    } else {
        fallback_rsd_port
    };

    // Stage 5: Spin up the userspace software TCP/IP stack over the CoreDeviceProxy tunnel.
    let adapter = match proxy.create_software_tunnel() {
        Ok(a) => a,
        Err(e) => {
            let _ = ready_tx.send(Err(format!(
                "[Stage 5: create_software_tunnel] failed: {e:?}"
            )));
            return;
        }
    };
    let mut adapter = adapter.to_async_handle();

    // Stage 6: Connect to RSD over the software tunnel.
    let rsd_stream = match adapter.connect(effective_rsd_port).await {
        Ok(s) => s,
        Err(e) => {
            let _ = ready_tx.send(Err(format!(
                "[Stage 6: RSD connect] port {effective_rsd_port} failed: {e:?}"
            )));
            return;
        }
    };

    // Stage 7: Perform the Remote Service Discovery (RSD) handshake.
    let mut handshake = match RsdHandshake::new(rsd_stream).await {
        Ok(h) => h,
        Err(e) => {
            let _ = ready_tx.send(Err(format!(
                "[Stage 7: RsdHandshake::new] failed: {e:?}"
            )));
            return;
        }
    };

    // Stage 8: Open DVT RemoteServerClient over RSD.
    let mut remote_server = match RemoteServerClient::connect_rsd(&mut adapter, &mut handshake).await
    {
        Ok(rs) => rs,
        Err(e) => {
            let _ = ready_tx.send(Err(format!(
                "[Stage 8: RemoteServerClient::connect_rsd] failed: {e:?}"
            )));
            return;
        }
    };

    // Stage 9: Read the initial server capability frame.
    if let Err(e) = remote_server.read_message(0).await {
        let _ = ready_tx.send(Err(format!(
            "[Stage 9: RemoteServerClient::read_message(0)] failed: {e:?}"
        )));
        return;
    }

    // Stage 10: Open the LocationSimulation DVT channel.
    let mut location_client = match LocationSimulationClient::new(&mut remote_server).await {
        Ok(client) => client,
        Err(e) => {
            let _ = ready_tx.send(Err(format!(
                "[Stage 10: LocationSimulationClient::new] failed: {e:?}"
            )));
            return;
        }
    };

    let _ = ready_tx.send(Ok(()));

    // Keep the software tunnel, RemoteServerClient, and LocationSimulationClient alive
    // on this task while servicing commands from Swift.
    while let Some(cmd) = cmd_rx.recv().await {
        match cmd {
            BridgeCommand::SimulateLocation {
                latitude,
                longitude,
                reply,
            } => {
                let result = location_client
                    .set(latitude, longitude)
                    .await
                    .map_err(|e| format!("LocationSimulation set failed: {e}"));
                let _ = reply.send(result);
            }
            BridgeCommand::StopLocation { reply } => {
                let result = location_client
                    .clear()
                    .await
                    .map_err(|e| format!("LocationSimulation clear failed: {e}"));
                let _ = reply.send(result);
            }
            BridgeCommand::Disconnect { reply } => {
                let _ = reply.send(());
                break;
            }
        }
    }
}

/// Connects to an external local loopback tunnel (e.g., LocalDevVPN) using the
/// imported `pair_record.plist`, performs CoreDeviceProxy/RSD setup, and opens
/// the DVT `LocationSimulation` channel.
#[no_mangle]
pub unsafe extern "C" fn dvt_bridge_connect(
    pairing_record_path: *const c_char,
    loopback_address: *const c_char,
    rsd_port: u16,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    let pairing_path = match parse_cstr(pairing_record_path, "pairing_record_path") {
        Ok(p) => p,
        Err(msg) => {
            write_error(err_buf, err_buf_len, &msg);
            return -1;
        }
    };

    let addr_raw = if loopback_address.is_null() {
        DEFAULT_LOOPBACK_IP.to_string()
    } else {
        match parse_cstr(loopback_address, "loopback_address") {
            Ok(s) if !s.trim().is_empty() => s.trim().to_string(),
            Ok(_) => DEFAULT_LOOPBACK_IP.to_string(),
            Err(msg) => {
                write_error(err_buf, err_buf_len, &msg);
                return -1;
            }
        }
    };

    let loopback_ip: IpAddr = match addr_raw.parse() {
        Ok(ip) => ip,
        Err(e) => {
            write_error(
                err_buf,
                err_buf_len,
                &format!("Invalid loopback IP '{addr_raw}': {e}"),
            );
            return -1;
        }
    };

    let rt = match runtime() {
        Ok(rt) => rt,
        Err(msg) => {
            write_error(err_buf, err_buf_len, &msg);
            return -1;
        }
    };

    disconnect_existing(rt);

    let (cmd_tx, cmd_rx) = mpsc::unbounded_channel();
    let (ready_tx, ready_rx) = oneshot::channel();

    if let Err(e) = std::thread::Builder::new()
        .name("dvtbridge-session".to_string())
        .spawn(move || {
            let session_rt = match tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            {
                Ok(rt) => rt,
                Err(err) => {
                    let _ = ready_tx.send(Err(format!(
                        "Failed to initialize session Tokio runtime: {err}"
                    )));
                    return;
                }
            };

            session_rt.block_on(run_session_task(
                pairing_path,
                loopback_ip,
                rsd_port,
                ready_tx,
                cmd_rx,
            ));
        })
    {
        write_error(
            err_buf,
            err_buf_len,
            &format!("Failed to spawn DVT session thread: {e}"),
        );
        return -1;
    }

    let connect_result = rt.block_on(async {
        match tokio::time::timeout(CONNECT_TIMEOUT, ready_rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_)) => Err("DVT session task terminated unexpectedly during connect".to_string()),
            Err(_) => Err(format!(
                "Timed out connecting to {loopback_ip} after {}s (is LocalDevVPN running?)",
                CONNECT_TIMEOUT.as_secs()
            )),
        }
    });

    match connect_result {
        Ok(()) => {
            let mut guard = session_slot()
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            *guard = Some(SessionHandle { cmd_tx });
            0
        }
        Err(msg) => {
            write_error(err_buf, err_buf_len, &msg);
            -1
        }
    }
}

/// Sends a simulated GPS coordinate to the active DVT `LocationSimulation` session.
#[no_mangle]
pub unsafe extern "C" fn dvt_bridge_simulate_location(
    latitude: f64,
    longitude: f64,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    let rt = match runtime() {
        Ok(rt) => rt,
        Err(msg) => {
            write_error(err_buf, err_buf_len, &msg);
            return -1;
        }
    };

    let cmd_tx = {
        let guard = session_slot()
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        match guard.as_ref() {
            Some(handle) => handle.cmd_tx.clone(),
            None => {
                write_error(err_buf, err_buf_len, "DVT bridge is not connected");
                return -1;
            }
        }
    };

    let (reply_tx, reply_rx) = oneshot::channel();
    if cmd_tx
        .send(BridgeCommand::SimulateLocation {
            latitude,
            longitude,
            reply: reply_tx,
        })
        .is_err()
    {
        write_error(err_buf, err_buf_len, "DVT session channel closed");
        return -1;
    }

    let result = rt.block_on(async {
        match tokio::time::timeout(RPC_TIMEOUT, reply_rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_)) => Err("DVT session dropped before replying".to_string()),
            Err(_) => Err("Timed out waiting for simulateLocation reply".to_string()),
        }
    });

    match result {
        Ok(()) => 0,
        Err(msg) => {
            write_error(err_buf, err_buf_len, &msg);
            -1
        }
    }
}

/// Stops location simulation (`clear`) and restores real hardware GPS.
#[no_mangle]
pub unsafe extern "C" fn dvt_bridge_stop_location(
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32 {
    let rt = match runtime() {
        Ok(rt) => rt,
        Err(msg) => {
            write_error(err_buf, err_buf_len, &msg);
            return -1;
        }
    };

    let cmd_tx = {
        let guard = session_slot()
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        match guard.as_ref() {
            Some(handle) => handle.cmd_tx.clone(),
            None => {
                // Already disconnected; nothing to stop.
                return 0;
            }
        }
    };

    let (reply_tx, reply_rx) = oneshot::channel();
    if cmd_tx
        .send(BridgeCommand::StopLocation { reply: reply_tx })
        .is_err()
    {
        return 0;
    }

    let result = rt.block_on(async {
        match tokio::time::timeout(RPC_TIMEOUT, reply_rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_)) => Err("DVT session dropped before replying to stopLocation".to_string()),
            Err(_) => Err("Timed out waiting for stopLocation reply".to_string()),
        }
    });

    match result {
        Ok(()) => 0,
        Err(msg) => {
            write_error(err_buf, err_buf_len, &msg);
            -1
        }
    }
}

/// Disconnects and tears down the active DVT session and software tunnel.
#[no_mangle]
pub extern "C" fn dvt_bridge_disconnect() {
    if let Ok(rt) = runtime() {
        disconnect_existing(rt);
    }
}

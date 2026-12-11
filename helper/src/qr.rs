use image::RgbaImage;

/// Scan a QR code from either a base64-encoded image or a screenshot.
/// Returns the decoded text, or None if no QR code was found.
pub fn scan_qr(image_data: Option<&str>) -> Result<Option<String>, String> {
    let img = if let Some(data) = image_data {
        decode_base64_image(data)?
    } else {
        capture_screen()?
    };

    let gray = image::DynamicImage::ImageRgba8(img).into_luma8();
    decode_qr(&gray)
}

fn decode_base64_image(data: &str) -> Result<RgbaImage, String> {
    use base64::Engine;
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data)
        .map_err(|_| "invalid-image".to_string())?;
    let img = image::load_from_memory(&bytes).map_err(|_| "invalid-image".to_string())?;
    Ok(img.into_rgba8())
}

#[cfg(not(target_os = "linux"))]
fn capture_screen() -> Result<RgbaImage, String> {
    let monitors = xcap::Monitor::all().map_err(|e| format!("Failed to list monitors: {e}"))?;
    let monitor = monitors
        .into_iter()
        .find(|m| m.is_primary().unwrap_or(false))
        .or_else(|| xcap::Monitor::all().ok().and_then(|m| m.into_iter().next()))
        .ok_or_else(|| "No monitors found".to_string())?;

    monitor
        .capture_image()
        .map_err(|e| format!("Failed to capture screenshot: {e}"))
}

// Screenshots may contain secrets, so Linux capture avoids files where it can.
// X11 is read directly into memory, and grim writes to a pipe. Tools that
// require an output path write into a private directory, preferably in the
// per-user runtime tmpfs, which is removed after reading.
#[cfg(target_os = "linux")]
fn capture_screen() -> Result<RgbaImage, String> {
    let wayland = std::env::var_os("WAYLAND_DISPLAY").is_some()
        || std::env::var("XDG_SESSION_TYPE").is_ok_and(|t| t == "wayland");
    // XWayland only exposes X11 clients, so the root window is not a usable
    // screenshot in a Wayland session.
    if !wayland && std::env::var_os("DISPLAY").is_some() {
        match capture_x11() {
            Ok(img) => return Ok(img),
            Err(e) => log::debug!("X11 screen capture failed: {e}"),
        }
    }

    match capture_grim() {
        Ok(img) => return Ok(img),
        Err(e) => log::debug!("grim screen capture failed: {e}"),
    }

    let dir = PrivateDir::new().map_err(|e| format!("Failed to create temp dir: {e}"))?;
    let path = dir.0.join("screenshot.png");
    let path_str = path.to_str().ok_or("Invalid temp path")?;
    let tools: [(&str, &[&str]); 2] = [
        ("gnome-screenshot", &["-f", path_str]),
        ("spectacle", &["-b", "-n", "-o", path_str]),
    ];
    for (tool, args) in tools {
        match screenshot_command(tool).args(args).status() {
            Ok(status) if status.success() => {
                // Tools can exit successfully without producing a usable
                // file (GNOME 49+ blocks gnome-screenshot); try the next one.
                match image::open(&path) {
                    Ok(img) => return Ok(img.into_rgba8()),
                    Err(e) => log::debug!("{tool} produced no usable image: {e}"),
                }
            }
            Ok(status) => log::debug!("{tool} failed: {status}"),
            Err(e) => log::debug!("{tool} failed: {e}"),
        }
    }

    // The portal is the last resort; its failure reason is the decisive one.
    let portal_err = match capture_portal() {
        Ok(img) => return Ok(img),
        Err(e) => e,
    };
    log::warn!("portal screen capture failed: {portal_err}");
    Err(format!("Unable to capture screenshot ({portal_err})"))
}

#[cfg(target_os = "linux")]
fn capture_x11() -> Result<RgbaImage, String> {
    use x11rb::connection::Connection;
    use x11rb::protocol::xproto::{ConnectionExt, ImageFormat, ImageOrder};

    let (conn, screen_num) = x11rb::connect(None).map_err(|e| e.to_string())?;
    let setup = conn.setup();
    let screen = setup.roots.get(screen_num).ok_or("Invalid X11 screen")?;
    let (width, height) = (screen.width_in_pixels, screen.height_in_pixels);
    let reply = conn
        .get_image(ImageFormat::Z_PIXMAP, screen.root, 0, 0, width, height, !0)
        .map_err(|e| e.to_string())?
        .reply()
        .map_err(|e| e.to_string())?;
    let bits_per_pixel = setup
        .pixmap_formats
        .iter()
        .find(|f| f.depth == reply.depth)
        .map(|f| f.bits_per_pixel)
        .ok_or("Unknown X11 pixmap format")?;
    let visual = screen
        .allowed_depths
        .iter()
        .flat_map(|d| &d.visuals)
        .find(|v| v.visual_id == reply.visual)
        .ok_or("Unknown X11 visual")?;
    x11_to_rgba(
        reply.data,
        u32::from(width),
        u32::from(height),
        bits_per_pixel,
        setup.image_byte_order == ImageOrder::MSB_FIRST,
        [visual.red_mask, visual.green_mask, visual.blue_mask],
    )
}

/// Convert a 32-bit-per-pixel X11 ZPixmap to RGBA.
#[cfg(target_os = "linux")]
fn x11_to_rgba(
    mut data: Vec<u8>,
    width: u32,
    height: u32,
    bits_per_pixel: u8,
    msb_first: bool,
    masks: [u32; 3],
) -> Result<RgbaImage, String> {
    if bits_per_pixel != 32 {
        return Err(format!("Unsupported X11 pixel size: {bits_per_pixel}"));
    }
    if masks
        .iter()
        .any(|&m| m.count_ones() != 8 || m >> m.trailing_zeros() != 0xff)
    {
        return Err(format!("Unsupported X11 color masks: {masks:x?}"));
    }
    let len = width as usize * height as usize * 4;
    if data.len() < len {
        return Err("Truncated X11 image".to_string());
    }
    data.truncate(len);
    let shifts = masks.map(|m| m.trailing_zeros());
    for px in data.as_chunks_mut::<4>().0 {
        let value = if msb_first {
            u32::from_be_bytes(*px)
        } else {
            u32::from_le_bytes(*px)
        };
        for (c, shift) in shifts.iter().enumerate() {
            px[c] = (value >> shift) as u8;
        }
        px[3] = 0xff;
    }
    RgbaImage::from_raw(width, height, data).ok_or_else(|| "Invalid X11 image".to_string())
}

#[cfg(target_os = "linux")]
fn capture_grim() -> Result<RgbaImage, String> {
    let output = screenshot_command("grim")
        .arg("-")
        .stdout(std::process::Stdio::piped())
        .output()
        .map_err(|e| e.to_string())?;
    if !output.status.success() {
        return Err(output.status.to_string());
    }
    image::load_from_memory(&output.stdout)
        .map(|img| img.into_rgba8())
        .map_err(|e| e.to_string())
}

/// Stages reported by the portal capture worker thread.
#[cfg(target_os = "linux")]
enum PortalStage {
    /// The portal accepted the request; carries its object path so a timed-out
    /// request can be cancelled.
    Requested(zbus::OwnedObjectPath),
    Finished(Result<RgbaImage, String>),
}

/// Capture the screen through the xdg-desktop-portal Screenshot portal.
///
/// Last-resort fallback for Wayland sessions where no direct or tool-based
/// method works; GNOME 49+ revoked third-party access to the private Shell
/// screenshot API, making the portal the only sanctioned route there.
///
/// The call runs on a worker thread so an unresponsive portal cannot block
/// the RPC handler; on timeout the pending request is cancelled.
#[cfg(target_os = "linux")]
fn capture_portal() -> Result<RgbaImage, String> {
    use std::sync::mpsc;
    use std::time::Duration;

    const REQUEST_TIMEOUT: Duration = Duration::from_secs(10);
    const RESPONSE_TIMEOUT: Duration = Duration::from_secs(30);

    let (tx, rx) = mpsc::channel();
    std::thread::Builder::new()
        .name("portal-screenshot".to_string())
        .spawn(move || portal_screenshot_worker(tx, REQUEST_TIMEOUT))
        .map_err(|e| format!("Failed to start portal capture: {e}"))?;

    let request = match rx.recv_timeout(REQUEST_TIMEOUT) {
        Ok(PortalStage::Requested(path)) => path,
        Ok(PortalStage::Finished(result)) => return result,
        Err(mpsc::RecvTimeoutError::Timeout) => {
            return Err("Portal did not accept the screenshot request".to_string());
        }
        Err(mpsc::RecvTimeoutError::Disconnected) => {
            return Err("Portal capture failed".to_string());
        }
    };

    match rx.recv_timeout(RESPONSE_TIMEOUT) {
        Ok(PortalStage::Finished(result)) => result,
        Ok(PortalStage::Requested(_)) => unreachable!("portal sent two requests"),
        Err(mpsc::RecvTimeoutError::Timeout) => {
            // Cancel the pending request so the worker thread can finish.
            cancel_portal_request(&request);
            Err("Portal screenshot timed out".to_string())
        }
        Err(mpsc::RecvTimeoutError::Disconnected) => Err("Portal capture thread died".to_string()),
    }
}

/// Best-effort cancellation of a pending portal request. Bounded by a short
/// method timeout so a wedged portal cannot stall the caller (which is itself
/// already on a timeout path).
#[cfg(target_os = "linux")]
fn cancel_portal_request(request: &zbus::OwnedObjectPath) {
    use std::time::Duration;
    use zbus::connection::Builder;

    // A second, short-lived connection: the worker's may be the wedged one.
    zbus::block_on(async {
        let Ok(conn) = Builder::session()
            .method_timeout(Duration::from_secs(5))
            .build()
            .await
        else {
            return;
        };
        let _ = conn
            .call_method(
                Some("org.freedesktop.portal.Desktop"),
                "/org/freedesktop/portal/desktop",
                Some("org.freedesktop.portal.Request"),
                "Close",
                &(request.clone(),),
            )
            .await;
    });
}

/// Best-effort explanation for a portal denial. GNOME 49+ requires a
/// one-time screenshot permission per systemd-unit identity, and the
/// consent prompt cannot be shown for background processes, so naming
/// the unit tells the log reader which identity needs granting.
#[cfg(target_os = "linux")]
fn portal_denial_hint() -> Option<String> {
    let cgroup = std::fs::read_to_string("/proc/self/cgroup").ok()?;
    let unit = app_unit_from_cgroup(&cgroup)?;
    Some(format!(
        "; this process runs in systemd unit '{unit}', which the portal uses \
         as the app identity; GNOME 49+ requires a one-time screenshot \
         permission per identity that cannot be prompted for background \
         processes"
    ))
}

/// Extract the `app-*` systemd unit name from /proc/self/cgroup content, if
/// any. Handles both cgroup v1 (one line per controller) and v2 (a single
/// `0::<path>` line).
#[cfg(target_os = "linux")]
fn app_unit_from_cgroup(cgroup: &str) -> Option<String> {
    cgroup.lines().find_map(|line| {
        let path = line.rsplit_once(':')?.1;
        path.split('/')
            .find(|component| component.starts_with("app-"))
            .map(str::to_string)
    })
}

/// Runs the portal interaction: subscribe, request, wait for the response.
/// `method_timeout` bounds each D-Bus call's reply; the screenshot result is
/// awaited by the caller via the channel instead.
#[cfg(target_os = "linux")]
fn portal_screenshot_worker(
    tx: std::sync::mpsc::Sender<PortalStage>,
    method_timeout: std::time::Duration,
) {
    use futures_util::StreamExt;
    use std::collections::HashMap;
    use std::num::NonZeroUsize;
    use zbus::connection::Builder;
    use zbus::match_rule::MatchRule;
    use zbus::message::Type;
    use zbus::{OwnedObjectPath, OwnedVariant, Variant};

    // zbus 6 has no blocking API; this dedicated thread drives the async one.
    let result = zbus::block_on(async {
        let conn = Builder::session()
            .method_timeout(method_timeout)
            .build()
            .await
            .map_err(|e| format!("Failed to connect to session bus: {e}"))?;

        // Subscribe before requesting, so a fast response cannot be missed.
        let rule = MatchRule::builder()
            .msg_type(Type::Signal)
            .interface("org.freedesktop.portal.Request")
            .member("Response")
            .path_namespace("/org/freedesktop/portal/desktop/request")
            .build()
            .map_err(|e| e.to_string())?;
        let mut responses = zbus::MessageStream::for_match_rule(
            rule,
            &conn,
            Some(NonZeroUsize::new(8).expect("non-zero")),
        )
        .await
        .map_err(|e| format!("Failed to watch portal responses: {e}"))?;

        let options: HashMap<&str, Variant> = [("interactive", Variant::from(false))]
            .into_iter()
            .collect();
        // Empty parent window: the helper has no window handle. D-Bus
        // strings carry no wire-level NULL, so the GNOME backend logs a
        // harmless warning interpreting "" as a window identifier.
        let reply = conn
            .call_method(
                Some("org.freedesktop.portal.Desktop"),
                "/org/freedesktop/portal/desktop",
                Some("org.freedesktop.portal.Screenshot"),
                "Screenshot",
                &("", options),
            )
            .await
            .map_err(|e| format!("Screenshot portal unavailable: {e}"))?;
        let request: (OwnedObjectPath,) = reply
            .body()
            .deserialize()
            .map_err(|e| format!("Unexpected portal reply: {e}"))?;
        let _ = tx.send(PortalStage::Requested(request.0.clone()));

        while let Some(message) = responses.next().await {
            let message = message.map_err(|e| format!("Portal signal error: {e}"))?;
            if message.header().path().map(|p| p.as_str()) != Some(request.0.as_str()) {
                continue;
            }
            let (code, results): (u32, HashMap<String, OwnedVariant>) = message
                .body()
                .deserialize()
                .map_err(|e| format!("Unexpected portal response: {e}"))?;
            if code != 0 {
                let msg = match code {
                    1 => "Portal screenshot cancelled".to_string(),
                    // OTHER: on GNOME this is typically the per-app screenshot
                    // permission being missing or denied.
                    2 => {
                        let mut m = "Portal screenshot denied".to_string();
                        if let Some(hint) = portal_denial_hint() {
                            m.push_str(&hint);
                        }
                        m
                    }
                    _ => format!("Portal screenshot failed (response {code})"),
                };
                return Err(msg);
            }
            let uri = results
                .get("uri")
                .and_then(|v| <&str>::try_from(v).ok())
                .ok_or("Portal response missing uri")?;
            let path = file_uri_to_path(uri)?;
            log::debug!("portal screenshot written to {}", path.display());
            // The portal picks the capture's location and it may contain
            // secrets, so remove it whether or not it could be read.
            let result = image::open(&path).map(|img| img.into_rgba8());
            let _ = std::fs::remove_file(&path);
            return result.map_err(|e| format!("Failed to open portal screenshot: {e}"));
        }
        Err("Portal closed without responding".to_string())
    });
    let _ = tx.send(PortalStage::Finished(result));
}

/// Convert a `file://` URI to a local path, percent-decoding as needed.
#[cfg(target_os = "linux")]
fn file_uri_to_path(uri: &str) -> Result<std::path::PathBuf, String> {
    let rest = uri
        .strip_prefix("file://")
        .ok_or_else(|| format!("Not a file URI: {uri}"))?;
    let (authority, path) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i..]),
        None => ("", ""),
    };
    if (!authority.is_empty() && authority != "localhost") || path.is_empty() {
        return Err(format!("Unsupported file URI: {uri}"));
    }
    let bytes = path.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let hex = std::str::from_utf8(&bytes[i + 1..i + 3]).map_err(|_| uri)?;
            decoded.push(
                u8::from_str_radix(hex, 16)
                    .map_err(|_| format!("Invalid escape in file URI: {uri}"))?,
            );
            i += 3;
        } else {
            decoded.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(decoded)
        .map(std::path::PathBuf::from)
        .map_err(|_| format!("Invalid UTF-8 in file URI: {uri}"))
}

/// Prepare a screenshot tool command that cannot read or write the RPC stream.
#[cfg(target_os = "linux")]
fn screenshot_command(program: &str) -> std::process::Command {
    use std::process::{Command, Stdio};

    let mut cmd = Command::new(program);
    cmd.stdin(Stdio::null()).stdout(Stdio::null());
    cmd
}

/// A newly created directory accessible only by the current user, removed on drop.
#[cfg(target_os = "linux")]
struct PrivateDir(std::path::PathBuf);

#[cfg(target_os = "linux")]
impl PrivateDir {
    fn new() -> std::io::Result<Self> {
        use std::os::unix::fs::DirBuilderExt;

        let base = std::env::var_os("XDG_RUNTIME_DIR")
            .map(std::path::PathBuf::from)
            .filter(|p| p.is_absolute() && p.is_dir())
            .unwrap_or_else(std::env::temp_dir);
        loop {
            let mut suffix = [0u8; 16];
            getrandom::fill(&mut suffix).map_err(std::io::Error::other)?;
            let path = base.join(format!("yubioath-qr-{}", hex::encode(suffix)));
            // mkdir fails rather than following an existing path or symlink.
            match std::fs::DirBuilder::new().mode(0o700).create(&path) {
                Ok(()) => return Ok(Self(path)),
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(e),
            }
        }
    }
}

#[cfg(target_os = "linux")]
impl Drop for PrivateDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn decode_qr(gray: &image::GrayImage) -> Result<Option<String>, String> {
    let mut prepared = rqrr::PreparedImage::prepare(gray.clone());
    let grids = prepared.detect_grids();
    for grid in grids {
        if let Ok((_, content)) = grid.decode() {
            return Ok(Some(content));
        }
    }
    Ok(None)
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::{Engine, engine::general_purpose::STANDARD};
    use image::{GrayImage, ImageFormat, Luma};
    use std::io::Cursor;

    fn qr_image() -> GrayImage {
        let modules = [
            "111111101101001111111",
            "100000101001101000001",
            "101110101110101011101",
            "101110101111001011101",
            "101110100111001011101",
            "100000101011101000001",
            "111111101010101111111",
            "000000000000000000000",
            "110011100001100101111",
            "000110010000010011100",
            "001110101110000010010",
            "101010011011000110010",
            "010001110001110100010",
            "000000001101000110100",
            "111111100010010011110",
            "100000101000010010000",
            "101110101011000000011",
            "101110100010011010001",
            "101110100011010010000",
            "100000101011110000000",
            "111111101100100110001",
        ];
        let mut image = GrayImage::from_pixel(116, 116, Luma([255]));
        for (y, row) in modules.iter().enumerate() {
            for (x, module) in row.bytes().enumerate() {
                if module == b'1' {
                    for dy in 0..4 {
                        for dx in 0..4 {
                            image.put_pixel(
                                (x as u32 + 4) * 4 + dx,
                                (y as u32 + 4) * 4 + dy,
                                Luma([0]),
                            );
                        }
                    }
                }
            }
        }
        image
    }

    fn png_base64(image: GrayImage) -> String {
        let mut bytes = Cursor::new(Vec::new());
        image.write_to(&mut bytes, ImageFormat::Png).unwrap();
        STANDARD.encode(bytes.into_inner())
    }

    #[test]
    fn decodes_qr_image() {
        let data = png_base64(qr_image());
        assert_eq!(
            scan_qr(Some(&data)).unwrap().as_deref(),
            Some("yubioath-qr-test")
        );
    }

    #[test]
    fn blank_image_has_no_qr_code() {
        let data = png_base64(GrayImage::from_pixel(116, 116, Luma([255])));
        assert_eq!(scan_qr(Some(&data)).unwrap(), None);
    }

    #[test]
    fn truncated_qr_image_is_unreadable() {
        let image = qr_image();
        let truncated = image::imageops::crop_imm(&image, 0, 0, 116, 58).to_image();
        let data = png_base64(truncated);
        assert_eq!(scan_qr(Some(&data)).unwrap(), None);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn converts_x11_pixels() {
        let masks = [0xff0000, 0x00ff00, 0x0000ff];
        let lsb = x11_to_rgba(vec![3, 2, 1, 0, 6, 5, 4, 0, 9], 2, 1, 32, false, masks).unwrap();
        assert_eq!(lsb.into_raw(), [1, 2, 3, 255, 4, 5, 6, 255]);
        let msb = x11_to_rgba(vec![0, 1, 2, 3], 1, 1, 32, true, masks).unwrap();
        assert_eq!(msb.into_raw(), [1, 2, 3, 255]);
        let bgr = x11_to_rgba(vec![1, 2, 3, 0], 1, 1, 32, false, [0xff, 0xff00, 0xff0000]);
        assert_eq!(bgr.unwrap().into_raw(), [1, 2, 3, 255]);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn rejects_unsupported_x11_pixels() {
        let masks = [0xff0000, 0x00ff00, 0x0000ff];
        assert!(x11_to_rgba(vec![0; 2], 1, 1, 16, false, masks).is_err());
        assert!(x11_to_rgba(vec![0; 3], 1, 1, 32, false, masks).is_err());
        assert!(x11_to_rgba(vec![0; 4], 1, 1, 32, false, [0xf800, 0x7e0, 0x1f]).is_err());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn private_dir_is_owner_only_and_removed() {
        use std::os::unix::fs::PermissionsExt;

        let dir = PrivateDir::new().unwrap();
        let path = dir.0.clone();
        std::fs::write(path.join("screenshot.png"), b"secret").unwrap();
        let mode = std::fs::metadata(&path).unwrap().permissions().mode();
        assert_eq!(mode & 0o077, 0);
        drop(dir);
        assert!(!path.exists());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn parses_file_uris() {
        use std::path::PathBuf;

        assert_eq!(
            file_uri_to_path("file:///home/user/Pictures/Screenshot.png").unwrap(),
            PathBuf::from("/home/user/Pictures/Screenshot.png")
        );
        assert_eq!(
            file_uri_to_path("file:///tmp/a%20b%C3%A9.png").unwrap(),
            PathBuf::from("/tmp/a b\u{e9}.png")
        );
        assert_eq!(
            file_uri_to_path("file://localhost/tmp/x.png").unwrap(),
            PathBuf::from("/tmp/x.png")
        );
        assert!(file_uri_to_path("http://example.com/x.png").is_err());
        assert!(file_uri_to_path("file://otherhost/tmp/x.png").is_err());
        assert!(file_uri_to_path("file://").is_err());
        assert!(file_uri_to_path("file:///tmp/%zz.png").is_err());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn extracts_app_unit_from_cgroup() {
        // cgroup v2, app launched by GNOME Shell (escaped dashes in unit name).
        assert_eq!(
            app_unit_from_cgroup(
                "0::/user.slice/user-1000.slice/user@1000.service/app.slice/\
                 app-gnome-jetbrains\\x2dstudio-796813.scope\n"
            ),
            Some("app-gnome-jetbrains\\x2dstudio-796813.scope".to_string())
        );
        // cgroup v2, plain session slice: no app identity.
        assert_eq!(
            app_unit_from_cgroup("0::/user.slice/user-1000.slice/user@1000.service\n"),
            None
        );
        // cgroup v1 style line among others.
        assert_eq!(
            app_unit_from_cgroup(
                "11:name=systemd:/user.slice/user-1000.slice/app-com.example.App-1.scope\n\
                 0::/\n"
            ),
            Some("app-com.example.App-1.scope".to_string())
        );
        // The app.slice container itself must not be mistaken for an app unit.
        assert_eq!(
            app_unit_from_cgroup("0::/user.slice/user-1000.slice/user@1000.service/app.slice\n"),
            None
        );
    }

    #[test]
    fn rejects_invalid_base64() {
        assert_eq!(scan_qr(Some("%%%")), Err("invalid-image".to_string()));
    }

    #[test]
    fn rejects_non_image_data() {
        let data = STANDARD.encode(b"not an image");
        assert_eq!(scan_qr(Some(&data)), Err("invalid-image".to_string()));
    }
}

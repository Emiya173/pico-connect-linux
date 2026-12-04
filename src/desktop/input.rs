//! Linux `/dev/uinput` virtual mouse & keyboard input injector.
//!
//! Translates PICO Connect desktop input events (`MotionEvent`, `MultiMotionEvent`,
//! `MultipleTouchEvent`, `InputDeviceEvent`) into Linux kernel evdev events so pointer
//! clicks, scrolling, and keyboard typing work on both Wayland (KDE Plasma) and X11!

use std::fs::{File, OpenOptions};
use std::io::Write;
use std::os::fd::AsRawFd;

use tracing::{debug, info, warn};

use crate::proto::ps_rpc::pico_connect::{
    InputDeviceEvent, InputDeviceType, MotionEvent, MultiMotionActionMasked, MultiMotionEvent,
    MultipleTouchEvent, TouchEventType,
};

// Linux evdev constants
const EV_SYN: u16 = 0x00;
const EV_KEY: u16 = 0x01;
const EV_REL: u16 = 0x02;
const EV_ABS: u16 = 0x03;

const SYN_REPORT: u16 = 0x00;
const REL_X: u16 = 0x00;
const REL_Y: u16 = 0x01;
const REL_WHEEL: u16 = 0x08;
const ABS_X: u16 = 0x00;
const ABS_Y: u16 = 0x01;

const BTN_LEFT: u16 = 0x110;
const BTN_RIGHT: u16 = 0x111;
const BTN_MIDDLE: u16 = 0x112;

// uinput ioctl numbers (x86_64 Linux)
const UI_DEV_CREATE: libc::c_ulong = 0x5501;
const UI_DEV_DESTROY: libc::c_ulong = 0x5502;
const UI_SET_EVBIT: libc::c_ulong = 0x4004_5564;
const UI_SET_KEYBIT: libc::c_ulong = 0x4004_5565;
const UI_SET_RELBIT: libc::c_ulong = 0x4004_5566;
const UI_SET_ABSBIT: libc::c_ulong = 0x4004_5567;
const UI_ABS_SETUP: libc::c_ulong = 0x401c_5504;
const UI_DEV_SETUP: libc::c_ulong = 0x405c_5503;

const ABS_MAX: i32 = 32767;

#[repr(C)]
struct InputId {
    bustype: u16,
    vendor: u16,
    product: u16,
    version: u16,
}

#[repr(C)]
struct UinputSetup {
    id: InputId,
    name: [u8; 80],
    ff_effects_max: u32,
}

#[repr(C)]
struct InputAbsinfo {
    value: i32,
    minimum: i32,
    maximum: i32,
    fuzz: i32,
    flat: i32,
    resolution: i32,
}

#[repr(C)]
struct UinputAbsSetup {
    code: u16,
    absinfo: InputAbsinfo,
}

#[repr(C)]
struct InputEvent {
    tv_sec: libc::time_t,
    tv_usec: libc::suseconds_t,
    type_: u16,
    code: u16,
    value: i32,
}

pub struct VirtualInputDevice {
    file: Option<File>,
}

impl VirtualInputDevice {
    pub fn try_open() -> Self {
        match Self::create_uinput() {
            Ok(f) => {
                info!("created /dev/uinput virtual mouse & keyboard device");
                Self { file: Some(f) }
            }
            Err(e) => {
                warn!("uinput unavailable ({e}); desktop input events will be logged only (add user to `input` group or grant /dev/uinput access)");
                Self { file: None }
            }
        }
    }

    fn create_uinput() -> anyhow::Result<File> {
        let file = OpenOptions::new().write(true).open("/dev/uinput")?;
        let fd = file.as_raw_fd();

        unsafe {
            let ioctl_u = |req: libc::c_ulong, val: libc::c_int| -> anyhow::Result<()> {
                if libc::ioctl(fd, req, val) < 0 {
                    Err(std::io::Error::last_os_error().into())
                } else {
                    Ok(())
                }
            };

            ioctl_u(UI_SET_EVBIT, EV_KEY as i32)?;
            ioctl_u(UI_SET_EVBIT, EV_REL as i32)?;
            ioctl_u(UI_SET_EVBIT, EV_ABS as i32)?;
            ioctl_u(UI_SET_EVBIT, EV_SYN as i32)?;

            // Mouse buttons + full standard keyboard keys (1..=248)
            ioctl_u(UI_SET_KEYBIT, BTN_LEFT as i32)?;
            ioctl_u(UI_SET_KEYBIT, BTN_RIGHT as i32)?;
            ioctl_u(UI_SET_KEYBIT, BTN_MIDDLE as i32)?;
            for key in 1..=248 {
                let _ = ioctl_u(UI_SET_KEYBIT, key);
            }

            ioctl_u(UI_SET_RELBIT, REL_X as i32)?;
            ioctl_u(UI_SET_RELBIT, REL_Y as i32)?;
            ioctl_u(UI_SET_RELBIT, REL_WHEEL as i32)?;

            ioctl_u(UI_SET_ABSBIT, ABS_X as i32)?;
            ioctl_u(UI_SET_ABSBIT, ABS_Y as i32)?;

            for code in [ABS_X, ABS_Y] {
                let abs = UinputAbsSetup {
                    code,
                    absinfo: InputAbsinfo {
                        value: 0,
                        minimum: 0,
                        maximum: ABS_MAX,
                        fuzz: 0,
                        flat: 0,
                        resolution: 0,
                    },
                };
                if libc::ioctl(fd, UI_ABS_SETUP, &abs as *const UinputAbsSetup) < 0 {
                    return Err(std::io::Error::last_os_error().into());
                }
            }

            let mut name = [0u8; 80];
            let label = b"PICO Connect Virtual Input";
            name[..label.len()].copy_from_slice(label);
            let setup = UinputSetup {
                id: InputId {
                    bustype: 0x06, // BUS_VIRTUAL
                    vendor: 0x2D40,
                    product: 0x0001,
                    version: 1,
                },
                name,
                ff_effects_max: 0,
            };
            if libc::ioctl(fd, UI_DEV_SETUP, &setup as *const UinputSetup) < 0 {
                return Err(std::io::Error::last_os_error().into());
            }
            if libc::ioctl(fd, UI_DEV_CREATE) < 0 {
                return Err(std::io::Error::last_os_error().into());
            }
        }
        Ok(file)
    }

    fn emit(&mut self, type_: u16, code: u16, value: i32) {
        let Some(ref mut f) = self.file else {
            return;
        };
        let ev = InputEvent {
            tv_sec: 0,
            tv_usec: 0,
            type_,
            code,
            value,
        };
        let bytes = unsafe {
            std::slice::from_raw_parts(
                (&ev as *const InputEvent) as *const u8,
                std::mem::size_of::<InputEvent>(),
            )
        };
        let _ = f.write_all(bytes);
    }

    fn sync(&mut self) {
        self.emit(EV_SYN, SYN_REPORT, 0);
    }

    fn move_abs_norm(&mut self, x_norm: f32, y_norm: f32) {
        let x = (x_norm.clamp(0.0, 1.0) * ABS_MAX as f32) as i32;
        let y = (y_norm.clamp(0.0, 1.0) * ABS_MAX as f32) as i32;
        self.emit(EV_ABS, ABS_X, x);
        self.emit(EV_ABS, ABS_Y, y);
    }

    pub fn handle_motion(&mut self, ev: &MotionEvent) {
        debug!(
            display = %ev.display_id,
            action = ev.action_event,
            x = ev.normalized_x,
            y = ev.normalized_y,
            axis_type = ev.axis_type,
            axis_value = ev.axis_value,
            "Desktop MotionEvent"
        );
        self.move_abs_norm(ev.normalized_x, ev.normalized_y);
        // Android MotionEvent action mapping: 0=DOWN, 1=UP, 2=MOVE, 7=HOVER_MOVE, 8=SCROLL
        match ev.action_event {
            0 => self.emit(EV_KEY, BTN_LEFT, 1),
            1 => self.emit(EV_KEY, BTN_LEFT, 0),
            8 => {
                if ev.axis_value != 0 {
                    self.emit(EV_REL, REL_WHEEL, ev.axis_value);
                }
            }
            _ => {}
        }
        self.sync();
    }

    pub fn handle_multi_motion(&mut self, ev: &MultiMotionEvent) {
        if let Some(p) = ev.pointers.first() {
            self.move_abs_norm(p.x_norm, p.y_norm);
            match MultiMotionActionMasked::try_from(ev.action_masked).ok() {
                Some(MultiMotionActionMasked::KMultiMotionActionDown)
                | Some(MultiMotionActionMasked::KMultiMotionActionButtonPress) => {
                    let btn = match ev.buttons.unwrap_or(1) {
                        2 => BTN_RIGHT,
                        4 => BTN_MIDDLE,
                        _ => BTN_LEFT,
                    };
                    self.emit(EV_KEY, btn, 1);
                }
                Some(MultiMotionActionMasked::KMultiMotionActionUp)
                | Some(MultiMotionActionMasked::KMultiMotionActionButtonRelease) => {
                    self.emit(EV_KEY, BTN_LEFT, 0);
                    self.emit(EV_KEY, BTN_RIGHT, 0);
                    self.emit(EV_KEY, BTN_MIDDLE, 0);
                }
                _ => {}
            }
            self.sync();
        }
    }

    pub fn handle_touch(&mut self, ev: &MultipleTouchEvent) {
        for t in &ev.events {
            self.move_abs_norm(t.pos_x, t.pos_y);
            match TouchEventType::try_from(t.event_type).ok() {
                Some(TouchEventType::KTouchEventTypeDown) => self.emit(EV_KEY, BTN_LEFT, 1),
                Some(TouchEventType::KTouchEventTypeUp) => self.emit(EV_KEY, BTN_LEFT, 0),
                _ => {}
            }
            self.sync();
        }
    }

    pub fn handle_input_device(&mut self, ev: &InputDeviceEvent) {
        let dev_type = InputDeviceType::try_from(ev.r#type).unwrap_or(InputDeviceType::KInputDeviceNone);
        debug!(?dev_type, keycode = ev.keycode, down = ev.down, "Desktop InputDeviceEvent");
        match dev_type {
            InputDeviceType::KInputDeviceMouse => {
                if let Some(rel) = &ev.relative {
                    if rel.x != 0.0 {
                        self.emit(EV_REL, REL_X, rel.x as i32);
                    }
                    if rel.y != 0.0 {
                        self.emit(EV_REL, REL_Y, rel.y as i32);
                    }
                    if rel.z != 0.0 {
                        self.emit(EV_REL, REL_WHEEL, rel.z as i32);
                    }
                }
                if let Some(abs) = &ev.absolute {
                    self.move_abs_norm(abs.x, abs.y);
                }
                if ev.keycode > 0 {
                    let btn = match ev.keycode {
                        1 | 272 => BTN_LEFT,
                        2 | 273 => BTN_RIGHT,
                        3 | 274 => BTN_MIDDLE,
                        _ => BTN_LEFT,
                    };
                    self.emit(EV_KEY, btn, if ev.down { 1 } else { 0 });
                }
                self.sync();
            }
            InputDeviceType::KInputDeviceKeyboardUInput => {
                // Direct Linux evdev keycode!
                if ev.keycode > 0 && ev.keycode < 256 {
                    self.emit(EV_KEY, ev.keycode as u16, if ev.down { 1 } else { 0 });
                    self.sync();
                }
            }
            InputDeviceType::KInputDeviceKeyboardAndroid
            | InputDeviceType::KInputDeviceKeyboardWindows
            | InputDeviceType::KInputDeviceKeyboardApple => {
                if let Some(code) = map_basic_keycode(dev_type, ev.keycode) {
                    self.emit(EV_KEY, code, if ev.down { 1 } else { 0 });
                    self.sync();
                }
            }
            _ => {}
        }
    }
}

impl Drop for VirtualInputDevice {
    fn drop(&mut self) {
        if let Some(ref f) = self.file {
            unsafe {
                let _ = libc::ioctl(f.as_raw_fd(), UI_DEV_DESTROY);
            }
        }
    }
}

/// Basic mapping for Android/Windows virtual keycodes to Linux evdev keycodes.
fn map_basic_keycode(dev_type: InputDeviceType, kc: i32) -> Option<u16> {
    match dev_type {
        InputDeviceType::KInputDeviceKeyboardAndroid => match kc {
            // AKEYCODE_0..9 (7..16) -> KEY_0..9
            7 => Some(11),
            8..=16 => Some((kc - 6) as u16),
            // AKEYCODE_ENTER=66, DEL=67, SPACE=62, ESC=111, TAB=61
            66 => Some(28),
            67 => Some(14),
            62 => Some(57),
            111 => Some(1),
            61 => Some(15),
            // AKEYCODE_A..Z (29..54)
            29 => Some(30), 30 => Some(48), 31 => Some(46), 32 => Some(32),
            33 => Some(18), 34 => Some(33), 35 => Some(34), 36 => Some(35),
            37 => Some(23), 38 => Some(36), 39 => Some(37), 40 => Some(38),
            41 => Some(50), 42 => Some(49), 43 => Some(24), 44 => Some(25),
            45 => Some(16), 46 => Some(19), 47 => Some(31), 48 => Some(20),
            49 => Some(22), 50 => Some(47), 51 => Some(17), 52 => Some(45),
            53 => Some(21), 54 => Some(44),
            _ => None,
        },
        InputDeviceType::KInputDeviceKeyboardWindows => match kc {
            0x08 => Some(14), // VK_BACK
            0x09 => Some(15), // VK_TAB
            0x0D => Some(28), // VK_RETURN
            0x1B => Some(1),  // VK_ESCAPE
            0x20 => Some(57), // VK_SPACE
            _ => None,
        },
        _ => None,
    }
}

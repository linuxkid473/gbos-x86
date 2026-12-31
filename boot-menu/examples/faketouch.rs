//! Test only: a virtual touchscreen (uinput) that taps once. faketouch WAIT_SECONDS X Y, X and Y in 0..1.
//! Lets a virtual machine without a touchscreen send the menu real kernel touch events.
use std::fs::OpenOptions;
use std::io::Write;
use std::os::fd::AsRawFd;
use std::thread::sleep;
use std::time::Duration;

extern "C" {
    fn ioctl(fd: i32, request: i32, ...) -> i32;
}

fn main() {
    let a: Vec<f32> = std::env::args().skip(1).map(|a| a.parse().unwrap()).collect();
    let mut f = OpenOptions::new().write(true).open("/dev/uinput").expect("uinput");
    let fd = f.as_raw_fd();
    let set = |request: u32, value: i32| assert!(unsafe { ioctl(fd, request as i32, value) } >= 0);
    set(0x4004_5564, 1); // UI_SET_EVBIT EV_KEY
    set(0x4004_5564, 3); // EV_ABS
    set(0x4004_5565, 0x14a); // UI_SET_KEYBIT BTN_TOUCH
    set(0x4004_556e, 1); // UI_SET_PROPBIT INPUT_PROP_DIRECT
    for axis in [0x35u16, 0x36] {
        set(0x4004_5567, axis as i32); // UI_SET_ABSBIT
        let mut setup = [0u8; 28]; // struct uinput_abs_setup
        setup[..2].copy_from_slice(&axis.to_le_bytes());
        setup[12..16].copy_from_slice(&10000i32.to_le_bytes()); // maximum
        assert!(unsafe { ioctl(fd, 0x401c_5504u32 as i32, setup.as_ptr()) } >= 0);
    }
    let mut dev = [0u8; 92]; // struct uinput_setup
    dev[..2].copy_from_slice(&6u16.to_le_bytes()); // BUS_VIRTUAL
    dev[8..18].copy_from_slice(b"test touch");
    assert!(unsafe { ioctl(fd, 0x405c_5503u32 as i32, dev.as_ptr()) } >= 0);
    assert!(unsafe { ioctl(fd, 0x5501) } >= 0); // UI_DEV_CREATE
    sleep(Duration::from_secs_f32(a[0]));
    let mut send = |kind: u16, code: u16, value: i32| {
        let mut e = [0u8; 24];
        e[16..18].copy_from_slice(&kind.to_le_bytes());
        e[18..20].copy_from_slice(&code.to_le_bytes());
        e[20..24].copy_from_slice(&value.to_le_bytes());
        f.write_all(&e).unwrap();
    };
    send(1, 0x14a, 1);
    send(3, 0x35, (a[1] * 10000.0) as i32);
    send(3, 0x36, (a[2] * 10000.0) as i32);
    send(0, 0, 0);
    sleep(Duration::from_millis(300));
    send(1, 0x14a, 0);
    send(0, 0, 0);
    sleep(Duration::from_secs(600));
}

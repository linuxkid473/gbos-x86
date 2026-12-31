# gbOS86 Image Builder

A native window (Rust, egui) over `../build.sh`: check the computer, choose an image, build it, write it to a USB stick, and pack a
hardware report for a bug. It still needs what `build.sh` needs (Docker; on Windows, WSL2 with Ubuntu and Docker Desktop).

    cargo run --release            # needs Rust from rustup.rs
    cargo test
    sh bundle-mac.sh               # after cargo build --release: a double-clickable .app (unsigned: right-click > Open)

Writing erases a disk. Only removable external USB disks are offered (on Windows: USB disks up to 260 GB), and bus and size are
checked again right before writing. Writing has not yet been tried on any system, and nothing has been tried on Windows or Linux.

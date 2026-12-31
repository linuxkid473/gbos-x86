# gbOS86 Image Builder

A native window (Rust, egui): check the computer, choose an image, build it, write it to a USB stick, and pack a hardware report
for a bug. It needs nothing else installed: no Docker, shell, Python, git or WSL.

The builder is `src/native/`. It takes the list of files and the download pins from `../build.sh` and
`../tools/make_gbos86_image.sh`, so change those there; a change to the image's layout or steps has to be made in both.
It runs without a window too:

    gbos86-builder --build --standard            # or --looper --data-size 8
    #   --repo DIR: use this checkout instead of downloading main.  --work DIR: default ~/gbos86-builder

    cargo run --release            # needs Rust from rustup.rs
    cargo test
    sh bundle-mac.sh               # after cargo build --release: a double-clickable .app (unsigned: right-click > Open)

Writing erases a disk. Only removable external USB disks are offered (on Windows: USB disks up to 260 GB), and bus and size are
checked again right before writing. Writing has not yet been tried on any system, and nothing has been tried on Windows or Linux.

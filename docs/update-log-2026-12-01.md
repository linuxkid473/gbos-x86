# What's new — 1 December 2026

This update brings the work done on the Dell Latitude 7320 (the tablet with a detachable keyboard)
into the main version of gbOS86. Most of it helps that laptop, and some of it helps every computer.

## Cameras
- **Better photos on the Latitude 7320.** Both cameras (front and back) can now use Intel's own
  camera software, the same kind Windows uses. Pictures look closer to what you get in Windows.
- **The back camera focuses by itself** and takes full-size photos.
- **Brightness slider** in the camera app: you can make a photo lighter or darker before taking it.
- **Fewer coloured spots and less "grain"** in photos taken in a dim room.
- **Skin and warm colours look right** again (they used to look a bit green indoors).
- **Camera effects** (like background blur in video calls) are set up to work without the special
  chip this laptop doesn't have (not tried on the laptop yet).

## Tablet and keyboard
- **The on-screen keyboard appears again** when the keyboard is taken off.
- **Plugging in a keyboard switches to "desktop mode"**, but only once you actually type on it, so a
  wireless mouse no longer fools it.

## Battery and sleep
- **The processor goes back to its normal energy-saving setting** after start-up, instead of running
  at full speed all the time. The laptop stays cooler and the battery lasts longer.
- **The system now records what keeps the laptop awake** while the screen is off, to help fix
  battery drain later.
- **Dell's own laptop features** (keyboard keys, battery settings) are now switched on, on every
  Dell, not only this one. This was broken for all computers before.

## Fingerprint reader
- **The fingerprint sensor recovers after sleep.** It used to stop answering after the laptop woke up.

## Screens and plugs
- **USB-C ports** now tell Android what is plugged in (charger, screen, phone).
- **External screens** can show protected video (needed by some streaming apps).

## Phone and apps
- **Phone Hub fixes** so the laptop and an Android phone can link up more reliably.
- **Bundled apps**: extra apps placed on the stick are installed automatically at start-up,
  including a tool to show your phone's screen on the laptop.

## Updates app
- **"gbOS86 updates" in Settings** (Settings > System > Software update).
- **You can hide the Updater app's icon** from the app list.

## Safety
- **Google's built-in firmware updaters are blocked.** They were made for Google's own laptops and
  could damage a normal computer by writing the wrong firmware.
- A few smaller fixes for storage, the security chip, and saving crash information.

## For people who build the system
- `tools/make_gbos86_image.sh --model latitude-7320` builds an image with the Latitude parts;
  normal images leave them out.
- The installer now copies the Intel camera files and the bundled apps to the internal disk.
- Downloads can be resumed: a file that is already there and correct is not downloaded again.
- Many of these changes were tested on the Latitude 7320. Others (Dell features on other Dells,
  USB-C, external-screen protection) are built and tested on the computer only, not yet on every laptop.

Next: [the second update of the same day](update-log-2026-12-01-2.md).

# Orange Pi Zero2 (Allwinner H616) Armbian build

A general-purpose Armbian build for the Orange Pi Zero2 (Allwinner H616, 1 GB RAM). The goal is that every feature of
the chip and the board works, and that every fix goes upstream. Until upstream has them, the fixes are carried here.

- Ubuntu 26.10 ("stonking") userspace
- Linux 7.3.x (Armbian `edge` branch plus our patch set; 7.3.7 in the current test kernels, 2026-12-10)
- U-Boot v2026.10, TF-A lts-v2.14.11 with native H616 suspend support
- Mesa 26.3.0 with our Mali-G31 fixes (panfrost, panvk, rusticl)
- FFmpeg, mpv and GStreamer rebuilt with hardware video decoding (V4L2 Request API)

This repository holds the build profile and the userspace patches. The kernel, U-Boot and TF-A patches live in our
Armbian fork, [SomeComputerGuy/build](https://github.com/SomeComputerGuy/build), branch `stonking-orangepizero2`.

## Variants

| `OPIZ2_VARIANT` | Image file | Contents |
|---|---|---|
| `minimal` (default) | `..._minimal.img.xz` | systemd-networkd, no recommended packages |
| `server` | `....img.xz` | Armbian's standard CLI set: NetworkManager, chrony, armbian-config, zsh |
| `desktop` | `..._xfce_desktop.img.xz` (with the default desktop) | server + XFCE desktop + FFmpeg and mpv with hardware decoding |

All three share the kernel, the firmware, the GPU stack (GLES, Vulkan, OpenCL), GStreamer with hardware decoding and
the hardware test tools (v4l-utils, vulkan-tools, clinfo, iperf3, i2c-tools and so on). FFmpeg and mpv are only in
the desktop variant.

The build profile is named `config-opiz2-printserver.conf` after its first use. Besides the board support it installs
a print and scan server in every variant: CUPS with the printer drivers of the Ubuntu archive, ipp-usb, SANE and
Avahi, with CUPS, ipp-usb and saned reachable from the local network. There is no build switch for it. To leave it
out, delete the function `post_family_config__opiz2_printserver_packages` from the profile; the related setup steps
are skipped when the packages are absent.

## Build

    git clone https://github.com/SomeComputerGuy/orangepizero2 && cd orangepizero2
    git clone -b stonking-orangepizero2 https://github.com/SomeComputerGuy/build armbian-build
    ./build-all.sh OPIZ2_WIFI_REGDOM=US                    # all three variants
    ./build.sh OPIZ2_VARIANT=server OPIZ2_WIFI_REGDOM=US   # one variant

Run as a normal user. `build.sh` first rebuilds the media and Mesa packages (`scripts/build-media-debs.sh`:
FFmpeg, mpv and GStreamer cross-build in an amd64 arm64 chroot, the rest keeps the rootless mmdebstrap build;
unchanged sources are skipped), then runs Armbian's `compile.sh` — in the LXD VM `armbian-build` as root when
that VM exists (no sudo password then), otherwise with sudo. For the desktop variant it also builds two Armbian packages
the desktop install needs and that are otherwise only on apt.armbian.com (`scripts/build-armbian-debs.sh`, same
requirements). Images land in `armbian-build/output/images/`.

Options (append to either command; Armbian's own `compile.sh` options also work):

| Option | Values | Default |
|---|---|---|
| `OPIZ2_VARIANT` | `minimal`, `server`, `desktop` (`build.sh` only; `build-all.sh` builds all three) | `minimal` |
| `OPIZ2_WIFI_REGDOM` | Two-letter country code, e.g. `US` (any case). Sets the WiFi regulatory domain at boot. A 5 GHz access point needs it. Any other value stops the build. | unset: world domain, then follows the access point |
| `OPIZ2_DESKTOP_DE` | Desktop environment of the desktop variant: `xfce`, `gnome` or another one armbian-config offers | `xfce` |
| `OPIZ2_ETH_MTU` | Ethernet MTU fixed at boot, 68 to 4070. Every host on the network segment must use the same MTU. | unset: 1500 |

Flash an image with any SD card writer, or with `sudo ./flash-sd.sh /dev/sdX`. It writes the newest image in
`armbian-build/output/images/` (whichever variant was built last), verifies it, and lists candidate devices when run
without one.

## Working here, not yet in mainline

Mainline status as of 2026-12-11 (Linux, U-Boot, TF-A, Mesa and FFmpeg development heads). Everything in
this section is in the current build and was verified on the board, either on an image or on a test kernel carrying
the same patch. "Sent" means submitted upstream and not merged yet.

Much of the video and display work builds on other people's patches that are not in mainline either: Jernej
Skrabec's H616 video engine, deinterlacer and display engine work, Paul Kocialkowski's H.264 stateless encode core,
Emmanuel Gil Peyrot's cedrus JPEG decoder, Jonas Karlman's FFmpeg V4L2 Request API series, and James Hilliard's
H616 UART series. Our patches sit on top of theirs.

### Hardware video decoding

Mainline gained basic H616 video engine support in the Linux 7.4 development cycle. This build adds decoding of the
formats below; the output matches the reference decoders. 4K playback at 24 to 60 fps with 0 dropped frames is
shown by the players' own counts with the current packages (see Testing), using the compressed (AFBC) frame
format, which a 4K60 screen needs because it takes much of the memory bandwidth. The newest runs have no picture
check (the capture card's still grab failed); the December TV run was judged by a camera (see Testing).

- VP9 profile 0 and profile 2 (10-bit) up to 4K, including resolution changes inside a stream.
- H.265 Main and Main10 up to 4K, and H.265 up to 6144x3456 (decoded at about 30 fps without a display); 6K 10-bit
  is shown at half size on this 1 GB board.
- 10-bit output as P010 or compressed AFBC, for H.265, VP9 and AVS2.
- AVS2 (8-bit and 10-bit, up to 4K) and AVS/AVS+, with new kernel interfaces for both.
- MPEG-4 Part 2, H.263 and Sorenson Spark up to 4080x2304; VC-1/WMV9; MPEG-1.
- H.264 4:0:0 (monochrome) streams.
- JPEG decoding in hardware (GStreamer and mpv; mpv plays 1080p60 and 4K30 MJPEG with 0 dropped frames in the
  December runs).
- The DI300 deinterlacer (board-tested 2026-11-03; later fixes not tested on the board).
- FFmpeg and mpv (desktop variant) and GStreamer (every variant) built to use these decoders, with software
  fallback for streams the hardware cannot decode; the fixes are board-checked at 1080p and 4K (see Testing).
  VC-1, AVS and AVS2 playback on a screen is not tested.

Upstream status: the new decoder interfaces (AVS, AVS2, MPEG-1, MPEG-4, VC-1) and our fixes are not sent yet; they
depend on the unposted base work. One fix for the mainline VP8 decoder is sent (linux-media). The FFmpeg hardware
decoding support depends on FFmpeg PR 20847, which is still open; five fixes for it are posted there. The MPEG-1
full-pel skipped-B fix is merged in FFmpeg (PR 26631, 2026-12-10); this build carries the upstream commits.

### Hardware video encoding

- H.264 encoder: baseline, main and high profile, CAVLC and CABAC, constant and variable bitrate, up to 4096x4096
  (4K at 36 fps measured).
- JPEG encoder (1080p at 123 fps measured).

Upstream status: not sent. Mainline has no encoder driver for this video engine, and the H.264 stateless encode
interface it uses is itself still under review.

### GPU (Mali-G31)

- Vulkan through panvk: the board reports Vulkan 1.3. Upstream Mesa does not enable panvk on this GPU generation by
  default because it is not conformant; the image enables it system-wide and carries fixes for the failures a full
  Vulkan conformance run found (4-wide subgroups, texel buffer and image layout fixes, crashes).
- OpenCL 3.0 through rusticl, with fixes for OpenCL programs that failed on this GPU (atomics on local memory,
  image and buffer copies, `sin()`/`cos()` with the distribution's libclc).
- Kernel: a GPU job that runs longer than the timeout is paused and resumed instead of the GPU being reset, and
  failed GPU memory mappings are cleaned up correctly.
- GPU frequency scaling (306 to 600 MHz) with thermal throttling, and a supply voltage floor that prevents
  corrupted 4K video decoding while the GPU idles.

Upstream status: the kernel GPU fixes are sent (dri-devel, v5) and passed again on the board on 2026-12-10
(long-running jobs soft-stopped, fault handling), now in the image branch; a fix for the GPU's memory management
unit interrupts is reviewed. The device tree changes are sent (v3). The Mesa
fixes are not sent upstream; they are in [our Mesa fork](https://github.com/SomeComputerGuy/mesa).

### Display engine

H616 HDMI output is not in mainline yet; the build gets it from patches the Armbian kernel already carries. On top
of them this build adds the following, verified by capturing the composed picture on the board and on a TV filmed
by a camera:

- A writeback connector that captures the display engine's output.
- Tear-free updates: plane and mixer registers are latched at vblank.
- Zero-copy scanout of the decoders' compressed AFBC output, and plane scaling.
- The pixel blend mode property on planes.

Upstream status: not sent; most of it waits for the H616 display support itself to be merged.

### Power management

- CPU idle states and suspend to RAM, implemented natively in TF-A (the H616 has no separate power controller
  firmware). 100 of 100 suspend/resume cycles passed with RTC wake-up.
- Bringing a CPU core back online while the others use the deep idle state could reset the board (3 of 3 runs,
  at about the 200th of 5000 hotplug cycles). Fixed in TF-A: 5000 of 5000 cycles clean, plus 50 suspend cycles.
- Thermal sensor alarm and shutdown interrupts.

Upstream status: the TF-A changes are in review (Gerrit 56325 and 56326, with the hotplug fix). Armbian merged
the idle and suspend support (#11317), the follow-up with the hotplug fix, and the fix that does not park cores
on the second die variant (#11716, 2026-12-07). The thermal
interrupts are not sent yet.

### Networking

- Gigabit Ethernet receive fix for this board (some boots had no working receive path).
- Jumbo frames up to 16 KB (MTU 16356, the datasheet limit), and a fix for the receive threshold setting of the
  Ethernet controller.
- Pause frames from the link partner are no longer passed up and counted as dropped packets.
- A fix for the Ethernet PHY's 25 MHz clock.
- WiFi and Bluetooth (UWE5622): no mainline driver exists; the build uses the out-of-tree vendor driver with our
  fixes: 5 GHz access point mode, regulatory domain handling for all countries, and Bluetooth start-up without the
  closed vendor helper program. A memory error check (KASAN) found an out-of-bounds read on every WiFi command and
  a use after free when a command times out; both are fixed in the driver repository, as is recovery when the WiFi
  firmware restarts (these three come with the next image).

Upstream status: the clock fix, an stmmac receive fix, the fix that drops received MAC control frames and the
dwmac-sun8i MDIO mux use-after-free fix are applied (net-next, 2026-12-07). Ethernet device tree fix sent (v3),
jumbo frames sent (net-next, v2; v3 waits for the MTU limit fix), the MTU limit fix sent (net, v2; v3 being
reworked after review). The WiFi and Bluetooth fixes are merged in the vendor driver
repository (armbian/uwe5622).

### Boot and firmware

- U-Boot talks to the power controller over RSB in the SPL, and retries transient memory training failures.
- Kernel address space randomisation (KASLR) seeded from the hardware random number generator in U-Boot.
- Reboots that hang in the kernel are reset by the watchdog: TF-A now restarts the watchdog counter when it resets
  the board (a reboot could otherwise end in a TF-A panic) and stops the watchdog on power-off; the image keeps
  the watchdog armed through reboots.

Upstream status: the RSB and memory training changes are sent to the U-Boot list and wait for review. The random
seed change is proposed to Armbian (PR #11320); it is not planned for mainline U-Boot, because it depends on an
unmerged crypto engine clock patch and U-Boot does not take AI-written code.

### Crypto engine and other SoC blocks

- Crypto engine: AES-XTS, AES-CTR, AES-CTS, CBC-MAC, 3DES-CTR and HMAC-SHA1/SHA256 in hardware. The engine is slower
  than the CPU's own AES instructions, so the kernel uses these only when asked for by driver name.
- SPI flash dual read.
- The 56-bit high-speed timer and the two A/V sync counters.
- UART FIFO configuration for the H616 (James Hilliard's series, tested here).

Upstream status: AES-XTS, the P-521 scalar multiplication fixes, SPI dual read and the Zero2 SPI flash dual
read device tree change are applied. AES-CTR, AES-CTS, CBC-MAC and HMAC support was dropped again: the engine
is slower than the CPU for these, and the CPU drivers keep priority anyway; it stays in the build and passes
the kernel self-tests. The rest is not sent yet. The UART series is posted by its author.

## Work in progress and pending

None of this is in the build yet unless stated.

GPU
- OpenGL ES 3.2 (geometry and tessellation shaders): in progress. On the board the conformance subsets show no
  regressions and no out-of-memory kills; one tessellation test still runs over the 30 s time limit. The build
  exposes OpenGL ES 3.1.
- OpenCL 2.0 features (shared virtual memory, generic address space, pipes, device-side enqueue): in the patch
  set now and passed the board checks on the fork build (18 of 18, 2026-12-04); the rebuilt packages still need
  their proof in the next image build. The kernel part is in the build.
- Vulkan 1.3: the full conformance run (3.2 million tests) finished on the board on a test kernel on 2026-11-14 with
  no GPU faults or hangs; 506 tests still fail, all in 5 already known groups.

Video
- H.264 encoder: intra refresh works on the board. Regions of interest (4, the hardware's limit): the feature
  retest fails 2 checks; being analysed.
  8x8 transform: a register sweep on the board (269 runs) found no setting that produces it; the engine reports
  version 0x12011, the revision the vendor's software never enables 8x8 on. The sweep also exposed a driver bug (a padded
  line stride overran a buffer), fixed on a test kernel; a wider probe is next.
- AVS2 background and S pictures: bit-exact on the board with new test streams (the official reference encoder is
  not public; streams made with an extended open encoder).
- GStreamer elements for MPEG-4, H.263, Sorenson Spark, AVS and AVS2: in the build; MPEG-4, H.263 and Spark are
  bit-exact on the board. Two 8-bit AVS2 streams needed a kernel fix (passed on a test kernel, not in the build yet).
- GStreamer H.264 encoder element: fixed in the build and passed on the board (I420, NV12, NV21, YV12).
- GStreamer: a hang when starting network streams and a V4L2 caps error fixed in the build, passed on the board.
- JPEG decoding: the kernel and GStreamer fixes are verified on the board (16 of 16 checks, both hardware
  decoders, broken-still handling; 2026-12-10), and the 16-bit DQT fix is in the image branch. The hardware
  JPEG encoder still has two output mismatches.
- G2D (2D graphics accelerator): the vendor's own drivers program it as we do, and the chip reports no mixer.
  The driver for the rotation unit passes its board checks on a test kernel (exact output, including 4:2:2
  formats and the refusal of packed YUV; 2026-12-10); not in the image yet.
- Protected video playback in browsers (Widevine): not started.

Display
- 10-bit, YUV 4:4:4/4:2:2/4:2:0 and HDR10 HDMI output: the code is in the build and passes register and capture
  checks on the board; shown on a TV before 2026-12-10 (see Testing). HLG, ALLM, Dolby Vision and 4096-wide
  modes: NOT TESTED — no TV on the bench since 2026-12-10, only a capture card.
- HDMI 3D (frame packing, top-and-bottom, side-by-side half): passes on the board on a test kernel (modes,
  registers and captured frames); it has not been tested with a 3D TV.
- HDR to SDR conversion in the display engine (3D lookup table with colour matrices): the first board run found
  kernel bugs (negative colour matrix values were rejected, wrong offset format, wrong interpolation reported);
  fixed, retest pending.
- Input format check of the display engine's video and UI layers: the first run after two scaler fixes still shows
  colour differences (small for 16-bit RGB formats, larger for YUV); being fixed.
- All 4 overlay layers per channel as planes: the first board run fails one of four checks (11
  cases); being analysed.
- Interlaced frame packing and side-by-side full output need changes to the shared DRM core: planned. 4K frame
  packing does not fit the display controller's 12-bit line counter.

Networking
- Jumbo frames up to the datasheet's 16 KB (MTU 16358): on a test kernel an idle link works both ways (TCP 982
  Mbit/s, no retransmits) and receive checksum offload is correct at every MTU tested. The earlier receive stall was the PC's
  USB adapter (its driver cannot send above MTU 16354). Traffic while memory and the video engine are busy failed:
  the memory controller gave Ethernet no priority, and 16 KB frames overflowed the receive buffer. The U-Boot
  and kernel fixes now pass on the test kernel (see Testing).
  2026-12-01, the next image's kernel: MTU 16356 and 9000 lose no frames one direction at a time (TCP 897-981
  Mbit/s, verified UDP), but with both directions at line rate at once the board's transmit runs short (19 frames
  at 16356, 2 at 9000), and at line rate even MTU 1500 loses 37-41 received frames because the board never sends
  pause frames. With the fixes on the latest test kernel the board passes everything: MTU 1500 and 16 KB jumbo
  frames both directions at once with 0 frames lost on the board, pause frames sent and obeyed, address filters
  and promiscuous mode, half duplex at 100 and 10 Mbit/s, VLAN and QinQ at all frame sizes. Not tested: obeying
  pause frames received on the wire (the PC's adapter sends none). The MTU and flow-control parts were picked
  into the image branch after passing on the test kernel (2026-12-10).
- Hardware checksums for frames larger than 1500 bytes: some sizes come out corrupted, so above MTU 1500 the kernel
  computes checksums in software. Not investigated yet.
- An Ethernet receive fix (a frame spread over several buffers was split when memory allocation failed): the build
  now carries the upstream fix (backport of 834ec9530832) instead of our own; one boot plus traffic passed on the
  board (930/940 Mbit/s at MTU 1500, no retransmits). In the build for the next image.
- Bluetooth LE connections: waiting for a test device. Wake-up from suspend by WiFi, Bluetooth or USB: not started.
- A mainline WiFi/Bluetooth driver for the UWE5622: long term.

Kernel and system
- Moved to the current Armbian main branch and Linux 7.3.7 (test kernels, 2026-12-10); the build follows
  Armbian's newest `edge` kernel again.
- Crypto engine RSA and ECC (ECDH, ECDSA sign and verify, P-192 to P-521): passed on the board on 2026-12-10 —
  signatures byte-identical to OpenSSL, computed on the engine; the set is in the image branch. The upstream
  P-521 scalar multiplication fixes are applied (see above).
- U-Boot keeps its environment in the SPI flash also when booting from the SD card, so `saveenv` works there:
  passed on the board. In the build for the next image, with `fw_printenv`/`fw_setenv` for Linux (not yet tested).
- Secure boot, OP-TEE and a firmware TPM without burning eFuses, shared with the Orange Pi 5 work: first round
  built on the PC (OP-TEE 4.11 port for the H616, TPM in OP-TEE, TF-A and U-Boot changes); board test pending.
- SPI 3-wire mode and frame sizes other than 8 bits.
- PWM capture, I2C DMA transfers, SPI and I2C target (slave) modes: in the build, not yet tested with a real
  signal or a second device.
- Out-of-memory handling on 1 GB: a process that runs out of memory can stall the board until the hardware watchdog
  resets it. One cause found on 2026-11-23: 10-bit 4K video decoding kept 590 MB of buffers. Playback to the
  screen now uses the decoder's compressed frames (240 MB, see Testing). The image also sets the multi-generational
  LRU's minimum TTL so the OOM killer runs instead of thrashing (board-verified: under ffmpeg load the control
  reset the board, with the setting ffmpeg was killed and the board stayed up). Programs that need uncompressed
  10-bit frames still use the large buffers.
- Megastress test: every engine of the chip loaded at the same time (several video decodes and the encoder, GPU,
  display, CPUs, memory, Ethernet, WiFi, USB camera, SD card, SPI flash, audio, crypto), each load checking its
  own output. Being written; the first combined-load runs ran out of memory, so the loads get a memory budget.
- About 5-8 % of boots of the server image (the desktop image has the same Plymouth) hang shortly after Linux starts
  until the hardware watchdog resets the board (first seen 2026-11-05, when the server image brought in the Plymouth
  boot splash; the minimal image has no Plymouth). Cause found with a repeated-boot test (4 hangs in 72 boots): systemd
  queries the screen console for its size, and when it takes the console's answer just before Plymouth reads it,
  Plymouth waits forever; console output then backs up and systemd blocks. Fixed in the build: our Plymouth rebuild
  carries the fix already proposed upstream (Plymouth merge request !523: Plymouth reads the terminal without
  blocking) plus upstream's fix for a related Plymouth hang; 0 hangs in 50 boots on the board with it. Separately,
  our systemd rebuild carries systemd's own upstream fix (skip the size query on a screen console, systemd 261.4);
  board test pending.
- A deeper idle state that powers off the whole CPU cluster: planned after the TF-A review.

Upstream
- The submissions listed under "Upstream status" below are waiting for review or for a maintainer to apply them.
- Everything marked "not sent" above goes upstream as its dependencies allow.

## Testing

All testing is done on one board, driven over serial, Ethernet and a switched power plug.

- All three Linux 7.3.4 images were built on 2026-11-13. The image check now covers all three variants in one run
  (the desktop gets its own checks: login, XFCE session, GPU, Vulkan and OpenCL, media players); it runs after the
  Vulkan conformance run.
- The 2026-11-12 images: the minimal image passed the full image check (kernel, boot, device checks, GLES, Vulkan,
  OpenCL, hardware decoding, JPEG; display tests not run without a monitor); the server image was flashed and
  booted.
- The previous image (2026-11-09) passed the full image check: boot and device checks, GLES, Vulkan, OpenCL,
  hardware decoding, JPEG.
- The kernel of the 2026-12-05 image build passed the Ethernet checks on the board (2026-12-06, 22 feature
  rows); the full three-variant image check has not run yet, and the many fixes picked into the image branch
  since (Ethernet, crypto engine, panfrost, JPEG) have no image build yet.
- Verified on the board over the course of the project: boot from SD card and from the SPI flash, network boot,
  CPU frequency scaling, thermal, CPU idle, suspend, Gigabit Ethernet at MTU 1500 one direction at a time (also 100 and 10 Mbit/s), WiFi client and
  access point on both bands, Bluetooth classic pairing and data transfer, the crypto engine and the random number
  generator, the watchdog. Reboots: 60 of 60 normal, forced and `reboot -ff` reboots came back, and a kernel
  oops during shutdown is reset by the watchdog in all three cases.
- Mesa 26.3.0 was compared on the board against the previous 26.2.4 build: no regressions in the GLES, Vulkan and
  OpenCL conformance subsets.
- Video decoders are checked bit-exact against reference decoders where the standard defines exact output.
- HDMI on a real TV (judged by a camera filming the screen): the latest mode, colour format and HDR run passed
  222 of 243 cases with no display underruns; the screen flashes at 4096 wide are fixed by an MBUS priority
  change. Game picture mode blanking on this TV is fixed on a test kernel (not in the build yet). Open: a few odd
  modes shown stretched.
  HDMI audio: 161 of 162 cases pass (LPCM up to 8 channels, compressed passthrough); one 8-channel case is
  being rechecked. Multichannel audio formats are NOT TESTED on the current bench (the capture card takes
  2-channel LPCM only).
- Video playback through GStreamer on the TV: with two kmssink fixes the picture is right in all 7 cases;
  1080p H.264 and VP9 play at full rate, 4K HEVC is far too slow (being fixed) and 1080p60 MJPEG drops a few frames.
  10-bit 4K VP9 now goes to the screen as the decoder's compressed (AFBC) frames: 4K60 at full rate with no
  dropped frames and the picture right, using 240 MB instead of 590 MB when played on its own. In the full test
  below, run right after mpv played the same clip, it timed out in the decoder (being checked). 10-bit 4K HEVC
  shows the right picture but is still slow.
  kmssink keeps the display's pixel aspect ratio over a mode change: passed on the board (2026-12-05).
- Full video test on the TV (112 cases: GStreamer and three mpv output modes, 1080p and 4K, judged by the camera),
  run 2026-11-26 with the packaged compressed-frame change: 24 of 103 judged cases pass, mostly failing on dropped
  frames. Open: 4K playback at 30 fps and above drops frames or is too slow in every player, mpv's overlay output
  shows a broken picture for 4K60 VP9 and the 400 Mbit/s 10-bit 4K HEVC clip in mpv reset the board. The H.264
  case that hung the video engine driver is fixed, and the camera now records the whole playback.
- 2026-11-28, mpv on the TV: its fast profile cuts the 1080p60 drops from about half the frames to 1-19 per clip,
  mostly at the start of playback; still failing, being fixed (not in the image yet). The 24-30 fps clips with
  audio play with 0 drops.
  4K still fails in every row: the video engine needs about 40 ms per H.264 4K picture and 19-36 ms per H.265 4K
  picture, against 33 ms for 30 fps and 17 ms for 60 fps.
- 2026-11-29, cause of the slow 4K decoding: with HDMI off the video engine meets the datasheet (H.264 4K about
  29 ms, H.265 4K about 14 ms per picture); a 4K60 desktop on the screen makes it 50-65 % slower. Decoding to the
  compressed (AFBC) format for H.264 too (new, exact against the uncompressed output) cuts the time under a 4K
  screen from 44.7 to 37.8 ms per H.264 4K picture and from 21-25 to 11-16 ms for H.265 and VP9: still too slow for
  H.264 4K30 and H.265 4K60. Not in the image yet; playback on the TV not tested yet.
- 2026-12-01, mpv on the TV (camera recording the whole playback, installed packages): 4K rows dropped 0 by
  the player's count in every row; the camera first flagged flashes, which on re-judging the clips were the
  TV's fade-in after mode sets (false flags): 7 pass, 3 unsure, 0 fail. 1080p60 in mpv: 100 of 100 rows
  dropped 0 by the player's count.
- 2026-11-29/30, the packages in this commit on the board with HDMI at 4K but no camera (frame counts from the
  players, not yet checked on the TV): mpv (overlay and GPU output) plays every 4K 24-60 fps test clip with 0
  dropped frames, the 4K60 HEVC film in its overlay output still drops 1 frame now and then (fix being tested).
  GStreamer drops 0 frames in 12 of 12 4K60/4K24 runs when a 2 s queue sits before the decoder, as playbin3 has;
  without it a slow SD card read stalls the decoder. A pause to buffer in mpv on a 4K film was traced to SD
  writes delaying the reads: mpv now reads 10 s ahead. A burst of SD writes still stalled 4K playback for 2-4 s
  in 3 of 10 runs, because mpv's own code is read back from the card; a different SD scheduler did not help
  (2026-12-01). Locking mpv's pages in memory did not stop the page-fault waits (0.04-0.28 s in 5 of 10 runs,
  no dropped frames in that run either way); being investigated.
  2026-12-05, both changes tested on the board under the same SD write bursts: GStreamer's playbin3,
  reading a local file 10 s ahead, dropped 0 frames (812 and 3615 without the change). mpv with `--mlock` no
  longer waits on page faults but still drops frames (87 in one 4K HEVC run): SD reads wait 7-16 s behind the
  queued writes. Cause found (reads queue behind every write with the "none" I/O scheduler); a scheduler fix
  is being tested.
- 2026-12-10, mpv with the current packages: all 26 in-scope 4K rows (24-60 fps: H.264, H.265 Main and
  Main10, VP9 profile 0 and 2, MPEG-4, MJPEG) dropped 0 frames in overlay and GPU output, by the players'
  counts; there is no picture check (the capture card's still grab returned corrupted frames). GStreamer 4K60
  rows also dropped 0 in the 2026-12-06 and 2026-12-08 runs. Still open: the SD write-burst fix is not proven
  (in the later runs the control stopped stalling too), and a silent board reset in one VP9 resolution-change
  case is being bisected on test kernels.
- HDMI CEC: NOT TESTED on the current bench (no TV since 2026-12-10). Before that, the bench used CEC to
  switch the TV on and to the board's input.
- U-Boot environment in the SPI flash on SD boots: 29 of 29 board checks pass, and booting from the SPI flash
  still works.
- The display engine behind the IOMMU: no IOMMU faults over console use, a 1080p60 mode change, 4K HEVC decoding
  (frames match the reference) and 4K HEVC playback on the TV. Open: 2 IOMMU faults seen once during 1080p60 H.264
  playback in mpv with GPU output (2026-11-28, being reproduced).
- Watchdog resets with the fixed TF-A on the SD card: 18 of 18 clean resets (the old firmware panicked in 13 of
  13); the SD card now carries the fixed bootloader.
- DRAM training after a hot reboot: the write-leveling failures come from the watchdog (warm) reset, not from
  the heat (26 of 52 hot watchdog resets needed the retry, 0 of 17 power cuts). Cause: the power controller keeps
  the DRAM supply on through a warm reset. A U-Boot change that switches it off for 200 ms first: 0 failures in 24
  hot watchdog resets on a test build.
- Ethernet on the next image's kernel (2026-12-05/06): every Ethernet feature check passed on the board: TCP both
  ways at MTU 1500 and at 16 KB jumbo frames (the only lost frames were counted by the test host's own adapter),
  VLAN and QinQ up to the top MTU, the address filters, promiscuous mode, 10 and 100 Mbit/s half duplex, pause
  frames sent and honoured; pause frames on the wire from the link partner are not tested (the test host sends
  none). The combined U-Boot memory bus (MBUS) change lost 0 frames in 24 two-way runs.
- TF-A change that parks the idle CPU cores at boot: H618 rev 2 boards panicked at every cold boot with it
  (reported on Armbian). The fixed version on this H616: 10 of 10 cold boots, CPU suspend available, 1043 CPU
  hotplug cycles in 5 minutes; the H618 rev 2 path itself cannot be run here.
- CPU hotplug with the deep idle state: 5000 of 5000 cycles with the fixed TF-A (the old code reset the board in 3
  of 3 runs), 12 of 12 clean first core start-ups, 50 of 50 suspend cycles.
- 2026-12-12/13 on test kernels: MPEG-1 hardware decoding matches the reference decoder bit for bit (129 of
  129 frames, D-pictures exact) with no MPEG-2 regression and GStreamer decoding all 7 streams; the rotate
  (G2D) driver survives unbind and rebind while a program is streaming, with no memory errors or leaks under
  the kernel's memory checkers; the panfrost GPU MMU interrupt fixes boot and pass on their own branch.
  GLES 3.2 tessellation: one conformance case is left, which takes 45.7 s against the test's 30 s limit;
  Arm's own driver is slower on the same work, so the time is set by the GPU.

Not tested yet, mostly for lack of hardware on the test bench:
composite video output, USB devices and USB boot, the 13-pin expansion board (IR receiver, line-out, two USB
ports), header pin loopbacks (I2C, SPI, UART, PWM), Bluetooth LE connections, the desktop on a display, and
end-to-end printing. Also NOT TESTED since the bench lost its TV on 2026-12-10 (a capture card is in its
place): 4096-wide HDMI modes, ALLM, HLG, Dolby Vision, multichannel HDMI audio and HDMI CEC. And Ethernet
above MTU 9216: the test host's adapter stops there now; the board side was run up to MTU 16356 on the
previous adapter.

## Upstream status

As of 2026-12-11.

- Linux kernel, applied: the H616 EMAC 25 MHz and S/PDIF clock fixes, the H616 PLL gate fix, crypto AES-XTS,
  the P-521 scalar multiplication fixes, SPI dual read, the Zero2 SPI NOR dual read device tree change, an
  stmmac receive fix, the dwmac-sun8i fix that drops received MAC control frames and the dwmac-sun8i MDIO mux
  use-after-free fix (both net-next, 2026-12-07).
- Linux kernel, sent and waiting: Zero2 device tree fixes and GPU frequency scaling (v3), Ethernet jumbo frames
  (v2), the dwmac-sun8i MTU limit (v2; v3 being reworked after review), an
  Ethernet driver error-path fix (v4; v5 being reworked after review), panfrost long-running jobs (v4), a panfrost
  MMU interrupt mask fix (reviewed), I2C EEPROM-target autoload, cedrus VP8 fix, nine generic cedrus fixes, a vt screen buffer allocation fix, MPEG-1
  decoding for cedrus (v2, with a v4l-utils companion; v3 being reworked after review). On hold at a maintainer's
  request until the H616 display driver is merged: an IOMMU fault-report fix.
- TF-A: H616 CPU idle and suspend, Gerrit changes 56325 and 56326, in review; watchdog restart on reset,
  Gerrit 56720, sent.
- U-Boot: power controller access over RSB in the SPL and MBUS priority for the MAHB port, waiting for review; the
  memory training retry is parked while the warm reset cause (see Testing) is fixed instead.
- FFmpeg: MPEG-4 software decoder and encoder fixes in pull requests 25898, 25903 and 25978; hardware decoding
  fixes posted on pull request 20847; the MPEG-1 full-pel skipped-B fix merged (PR 26631, 2026-12-10).
- Armbian: pull requests #11308, #11309, #11310, #11311, #11312, #11313, #11315, #11316, #11317, #11320, #11345,
  #11352, #11369, #11376, #11377, #11378, #11390, #11422, #11434, #11468 and #11716 are merged, as is the H616
  CPU hotplug fix follow-up; the WiFi/Bluetooth fixes of #11318 and #11319 went in through armbian/uwe5622#31.
  #11314 and #11321 are open.
- Driver repositories: rtl8189ES_linux#11 and #12, the rtl8189ES pin bump in armbian/build, and
  armbian/uwe5622#35 to #38 are merged; xradio#33 is open.
- Mesa and GStreamer: nothing sent.

## Repository contents

- `build.sh`, `build-all.sh`, `flash-sd.sh`: build one variant, build all variants, write an image to an SD card.
- `userpatches/`: the Armbian build profile (`config-opiz2-printserver.conf`), the image customisation script and
  a helper for the desktop variant.
- `patches/`: patches for the rebuilt packages: FFmpeg, mpv, GStreamer (plugins-bad and plugins-good) and Mesa.
  See `patches/ffmpeg/README.md` and `patches/mesa/README.md`.
- `scripts/build-media-debs.sh`: rebuilds those packages for arm64.
- `scripts/build-armbian-debs.sh`: builds the two Armbian packages the desktop variant needs.

## License

GPL-2.0-only. See `LICENSE`.

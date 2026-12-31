# Log Cam — Open Gate & 10-bit Apple Log for Base iPhone 17

A custom GPU-accelerated cinema camera app for iOS inspired by **Log Cam: Open Gate by RAW Cam**. It unlocks **10-bit Apple Log (Rec.2020)** and **4:3 Open Gate** video recording on non-Pro iPhones (such as the **iPhone 17 base model**) where Apple hides `AVCaptureColorSpace.appleLog` in software.

---

## How It Works Under the Hood

1. **Dual-Engine Sensor Capture (`LogCameraEngine.swift`)**
   - **Open Gate 4:3 (10-bit Sensor Stream):** Selects the full uncropped 4:3 native `AVCaptureDevice.Format` (up to `4032×3024` at 24/30fps) with stabilization cropping disabled and 10-bit BT.2020 HDR (`x420`) enabled.
   - **True RAW 4:3 (14-bit Bayer Zero-ISP):** Captures unbaked 14-bit Bayer RAW mosaic frames (`rgg4` / `bgg4` / `grb4` / `gbr4`), reads DNG `BlackLevel`, `WhiteLevel`, and `AsShotNeutral` white-balance metadata, and bypasses Apple's ISP sharpening and local tone-mapping completely.
   - **Cinema 4K 16:9 (Up to 60fps):** Streams `3840×2160` 10-bit HDR frames at 24/30/60fps with minimal thermal load.

2. **Real-Time Metal Compute Pipeline (`AppleLogShaders.metal` & `MetalLogProcessor.swift`)**
   - **5×5 Malvar-He-Cutler Edge-Directed Demosaicing** for 14-bit Bayer RAW frames.
   - **BT.2100 HLG / PQ / BT.709 Inverse EOTF** into **Scene-Referred Linear Rec.2020**.
   - **Official Apple Log Transfer Function:** Applies the exact piecewise parabolic shadow roll-off ($R_0 = -0.05641088, R_t = 0.01$) + logarithmic curve ($\gamma \log_2(R + \beta) + \delta$) anchoring 18% middle gray at `~0.4883` inside a 10-bit Rec.2020 `x420` container.
   - **Dual-Path Monitoring:** Simultaneously outputs flat 10-bit Apple Log to the hardware encoder while rendering a live **Apple Log → Rec.709** curve or user-imported **3D `.cube` LUT** (trilinear `.rgba16Float` 3D texture) at 60fps on the viewfinder.

3. **10-bit Hardware Encoding (`LogVideoRecorder.swift`)**
   - Feeds 10-bit `kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange` (`x420`) buffers straight into A19's hardware **HEVC Main10** encoder (100 / 200 / 300 Mbps, B-frame-free for smooth timeline scrubbing) or **ProRes 422 LT/HQ** alongside 48 kHz stereo audio.

---

## Building on Windows & Installing onto Your iPhone 17

Because Xcode only runs on macOS, this repo includes an automated **GitHub Actions macOS CI builder** (`.github/workflows/build-ipa.yml`) that compiles the Swift + Metal shaders and packages a ready-to-sideload **`LogCamera-Unsigned.ipa`**.

### Step 1: Push to GitHub & Download the `.ipa`
1. Create a new GitHub repository (private or public) and push this folder from PowerShell:
   ```powershell
   cd d:\LogCamera
   git init
   git add .
   git commit -m "Initial Apple Log Open Gate camera app"
   git branch -M main
   git remote add origin https://github.com/<YOUR_USERNAME>/<YOUR_REPO>.git
   git push -u origin main
   ```
2. Open your repository on GitHub → click the **Actions** tab → click the **Build Unsigned iOS IPA** workflow run.
3. Once it finishes (~2 minutes), scroll down to **Artifacts** and download **`LogCamera-Unsigned-IPA`** (unzip it to get `LogCamera-Unsigned.ipa`).

### Step 2: Sideload onto Your iPhone 17 from Windows
Use any free Apple ID sideloader on Windows:
- **Sideloadly (Fastest on Windows):**
  1. Open **Sideloadly**, connect your iPhone 17 via USB-C.
  2. Drag `LogCamera-Unsigned.ipa` into Sideloadly, enter your Apple ID, and click **Start**.
- **AltStore / SideStore:**
  1. Send `LogCamera-Unsigned.ipa` to your iPhone 17 (or iCloud Drive / Google Drive), open **AltStore** or **SideStore** → **My Apps** → **`+`** → select `LogCamera-Unsigned.ipa`.
- On your iPhone 17, make sure **Settings → Privacy & Security → Developer Mode** is turned **On**, and trust your developer certificate under **Settings → General → VPN & Device Management**.

---

## Fast USB Video Transfer & `.cube` LUT Loading on Windows

`UIFileSharingEnabled` is turned on in `Info.plist`, so you never have to wait for iCloud uploads:
1. Install **Apple Devices** (from the Microsoft Store) or **iTunes** on Windows and plug in your iPhone 17 via USB-C.
2. Select your iPhone → **Files** → **Log Cam**:
   - Drag **`Captures`** onto your PC desktop to copy uncompressed 10-bit Apple Log `.mov` clips at full USB speed.
   - Drop any 33× or 65× **`.cube`** LUTs into **`LUTs`** (or tap **LUT → Import 3D .cube LUT from Files** directly inside the app).

---

## Grading in DaVinci Resolve & Final Cut Pro

- **DaVinci Resolve (Color Space Transform / Color Managed):**
  - **Input Color Space:** `Rec.2020`
  - **Input Gamma:** `Apple Log`
  - **Output Color Space / Gamma:** `Rec.709` / `Gamma 2.4` (or `DaVinci Wide Gamut` for intermediate grading)
- **Final Cut Pro:**
  - Select your clip → **Inspector (Info → Extended)** → **Color Override / Camera LUT** → choose **`Apple Log - Rec.2020`**.

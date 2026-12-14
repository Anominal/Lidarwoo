# Installing PrismScan Native iOS LiDAR App (Windows PC — $0, Zero Licensing)

All Swift files in `PrismScan-iOS/` use **only Apple's built-in frameworks** (`SwiftUI`, `ARKit`, `RealityKit`, `ModelIO`, `MetalKit`, `SceneKit`). Zero third-party libraries or licenses.

## Steps on Your Windows PC
1. **Sync/Push this project to your GitHub account** using the GitHub button in AI Studio (make the repo **Public** for unlimited free macOS build minutes).
2. Open your repository on **github.com** → click the **Actions** tab → open the **Build iPhone LiDAR IPA** run (it starts automatically on push, or click **Run workflow**).
3. After ~2 minutes, scroll down to **Artifacts** and download **`PrismScan-iOS-LiDAR-IPA`** (contains `PrismScan-unsigned.ipa`).
4. On your Windows PC, install **Sideloadly** (free) + **iTunes / Apple Devices** (from Microsoft Store or Apple).
5. Plug your LiDAR iPhone (iPhone 12 Pro or newer Pro model) into your Windows PC via USB, drag `PrismScan-unsigned.ipa` into Sideloadly, enter your free Apple ID, and click **Start**.
6. On your iPhone:
   - Go to **Settings → General → VPN & Device Management** → tap your Apple ID → **Trust**.
   - If prompted, enable **Settings → Privacy & Security → Developer Mode**.

Open **PrismScan** on your iPhone to scan with real hardware LiDAR and export **STL, OBJ, PLY, USDA, and USDZ** via AirDrop & Files!

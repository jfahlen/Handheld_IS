# Handheld IS — serverless AVIRIS-3 / AVIRIS-5 field viewer
SwiftUI, iOS. Shows the RGB window around your GPS fix, the spectrum at your location (blue) and at
wherever you tap/drag (red). No server: everything is read directly from NASA's cloud archive.

Open `Handheld_IS.xcodeproj` in Xcode, pick your signing Team and your iPhone, and Run.
On first launch sign in with a (free) NASA Earthdata Login account; only a bearer token is kept, in the Keychain.

## How the data is read
- **Scene search:** CMR granule search (`AV3_L2A_RFL_2357`, `AV5_L2A_RFL_2484`) within 5 km of the fix. Public, no login.
- **Background image:** the public `*_RFL_ORT_BROWSE.jpg`, which is on the same pixel grid as the reflectance.
- **Reflectance:** HTTP range requests into the protected `*_RFL_ORT.nc` (netCDF4/HDF5) at the ORNL DAAC.
  The token is exchanged once per file for a signed CloudFront URL (valid ~1 h), which then serves byte ranges.
  `Cloud/HDF5.swift` is a minimal HDF5 reader (superblock v2, object headers, chunk B-tree) that finds
  the chunks; `Cloud/ChunkDecoder.swift` undoes shuffle + deflate with Apple's Compression framework.
- **Tiles:** reflectance is chunked as 10 bands × 256 × 256 px, so a spectrum requires a whole spatial tile
  (all bands): ≈ 40 MB for AVIRIS-3, ≈ 60 MB for AVIRIS-5, a few seconds on good LTE/Wi-Fi.
  Every spectrum inside that tile is then instant. Compressed tiles are kept in the app's Caches directory
  (Settings › Offline cache), so a site visited once (or pre-loaded on Wi-Fi) works without a connection.

## Testing in the simulator
Debug > Simulate Location (e.g. lat 34.16, lon −118.13). To skip the login screen:
`SIMCTL_CHILD_EARTHDATA_TOKEN=<token> xcrun simctl launch booted Jay.Handheld-IS` (Debug builds only).

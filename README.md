# Reel

Video and RAW stills for iPhone 13.

- 10-bit Apple Log, Log 2, Rec.709 and HLG
- 4K60 and 4:3 Open Gate (4032×3024), optional All-Intra
- Photo mode with HEIF, RAW (DNG) or RAW + HEIF
- Manual ISO, shutter, white balance and focus
- Zebras, false colour, histogram, horizon level
- Built-in 3D LUTs plus your own `.cube` files
- Gyroflow `.gcsv` logs

The iPhone 13 has no ProRAW. RAW files are standard Bayer DNGs from the 0.5x and 1x cameras.

Custom LUTs go in Files › On My iPhone › Reel › `_LUTs`.

## Build

1. Push this folder to a new GitHub repo.
2. Open **Actions** and run **Build unsigned IPA** (it also runs on every push).
3. Download **Reel-ipa** from the run's Artifacts and sideload it (Sideloadly, AltStore).

Bundle ID: `com.local.Reel`. Requires iOS 17 or later.

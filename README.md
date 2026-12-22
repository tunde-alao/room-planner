# Room Planner

A simple iPhone app, with no login. Scan a room with Apple's RoomPlan, tap **Upload & design**, and get 5 restyled versions of the room that aim to keep the same walls, windows, doors and proportions. Pick a favourite and the app makes a 10-second video tour of it. Everything runs through [fal](https://fal.ai):

1. **Scan.** RoomPlan's LiDAR scan produces the room model (walls, doors, windows, furniture, in meters). While you scan, the app keeps up to 40 candidate photos from the camera feed, whenever the view is new. Each keeps its camera position and lens data. After the scan, the app projects the 3D room into each candidate to work out what it shows: which windows and doors are whole, cut off or hidden behind a wall, and how much floor and ceiling is in frame. It scores them (level, floor showing, windows whole or out of shot, not blurred, no people) and keeps 6: the best one to redesign plus 5 facing other ways. The Review screen marks the best one **Redesign**; tap another photo to switch. Every candidate's scores go into `candidates.json` in the scan folder, for debugging.
2. **Claude** (`anthropic/claude-sonnet-5` through fal's `openrouter/router/vision`) reads the room model, the photos and any inspiration images. It is told which photo to redesign and what the scan says that photo shows, and writes 5 style prompts. In photo-only mode it picks the photo itself.
3. **Nano Banana Pro** (`fal-ai/nano-banana-pro/edit`) repaints that photo for each style. A fixed instruction in the app's code locks the camera framing, walls, windows (including what's hidden behind curtains), doors and proportions. With a scan, the app also adds the LiDAR measurements of what that photo shows (ceiling height, distance to the far wall, size and place of each whole window and door), for scale. Whether those measurements improve the results has **not been compared** side by side.
4. **The tour.** Tap **Make a drone tour** on a style and, with a scan, the app first restyles up to 4 of the room's other photos to match it (Claude writes a prompt per photo, Nano Banana Pro gets the photo plus the restyle you picked). Claude then plans a camera route through the restyled views, and **Kling v3 Pro** (`fal-ai/kling-video/v3/pro/image-to-video`) films a 10-second tour with those views as references (`@Element1`). Finished steps are kept, so retrying a failed tour only pays for what's missing. In photo-only mode there are no other views, so Kling films from the one restyled photo.

## Setup

You need a Mac with Xcode and a [fal](https://fal.ai) account with credit.

1. Copy the example file, then put your fal key in `.env`. The file is git-ignored.
   ```bash
   cp .env.example .env
   ```
   You can add `DEVELOPMENT_TEAM=YOURTEAMID` to `.env` too, so you don't have to pick a signing team in Xcode.
2. Open `RoomPlanner.xcodeproj` in Xcode. Under **Signing & Capabilities**, choose your team. If Xcode complains, change the bundle ID to something unique.
3. Plug in an iPhone or iPad with LiDAR (Pro models) and run.

The key is read when the app is built, so **rebuild after changing `.env`**.

**Devices without LiDAR, and the simulator:** these use **Use a room photo instead**. That runs the same pipeline without measurements. Test room photos are in `TestPhotos/` (from [Unsplash](https://unsplash.com/license)), and a saved example run is in `SampleRun/`.

## Cost per run (approximate)

| Step | Cost |
|---|---|
| Claude plan | ~$0.02 |
| 5 × Nano Banana Pro at 2K | ~$0.75 |
| Each tour: restyling up to 4 other views (scans only) | ~$0.60 |
| Each tour: Kling v3 Pro, 10 s, no audio | ~$1.12 |
| **Total** | **≈ $0.77 per run, plus about $1.75 per tour you make ($1.12 in photo-only mode)** |

Change the models, the number of styles, tour views and video length in `RoomPlanner/Pipeline/Models.swift` (`AppConfig`).

## Project layout

| Path | What it does |
|---|---|
| `RoomPlanner/Scanner/RoomScanView.swift` | RoomPlan capture screen; grabs still photos from the live AR feed |
| `RoomPlanner/Scanner/RoomModel.swift` | Turns the `CapturedRoom` into compact JSON for Claude (meters, wall/door/window positions, what each photo shows) |
| `RoomPlanner/Scanner/PhotoGeometry.swift` | Projects the room into each photo's camera: visible windows and doors, floor and ceiling share, photo score |
| `RoomPlanner/Fal/FalClient.swift` | fal storage upload, queue submit and poll |
| `RoomPlanner/Pipeline/DesignStudio.swift` | The Claude → Nano Banana → Kling pipeline |
| `RoomPlanner/Views/` | Home, Review and Studio screens |

The Xcode project is generated from `project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen). After adding or removing files, run `xcodegen generate`.

In Debug builds, launching with the `-demo` argument opens the Studio screen with saved results, without calling fal.

## Before sharing the built app

The fal key is compiled into the app, and anyone with the app can extract it. That's fine for testing on your own phone. Before you give the app to other people, put a small proxy in front of fal that holds the key and only allows these endpoints.

## Known limits

- **The full tour hasn't been run live from inside the app.** The same steps, done by hand on fal, gave a good tour. In the app they've only been tested against a stand-in for fal.
- **Room geometry is lightly tested:** synthetic rooms on a Mac, plus a few scans of one small real room. Debug builds draw the scan's windows (blue) and doors (orange) on the Review thumbnails, so you can check they line up.
- **The AI can still change things.** Some restyles pull the camera back or add small details, so don't treat them as measured plans.
- Your room photos and inspiration images are uploaded to fal, and the resulting links open without a login.
- Claude receives a compact summary of the RoomPlan scan (`RoomModel`), not the raw `CapturedRoom` JSON. The raw JSON and USDZ are saved on the device.

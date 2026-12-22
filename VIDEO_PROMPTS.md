# Prompts for the video

One prompt for each step in the script, written from what actually produced the final studio tour.

## 1. The scanner app ("create a simple app that uses the RoomPlan library")

```
Build a simple native SwiftUI iPhone app with no login. It uses Apple's RoomPlan to scan a room with the LiDAR camera.

While I walk around, quietly save a photo from the AR camera whenever the view has changed (a new direction or position). Skip blurry or steeply tilted frames, and save each photo's camera position and direction.

When the scan finishes, show the room's measurements: floor size, area in m² and sq ft, ceiling height, and every wall, window and door with its size. Save the scan as a JSON room model.

Then pick the best 6 photos. Use the room model to work out which windows and doors each photo shows whole. Prefer level photos that show the floor and a full wall, skip photos with people in them, and pick photos facing different directions. Show them as thumbnails, and let me tap one to choose the view to redesign.

Keep the UI simple: one Scan button and a results screen.
```

## 2. Claude + Nano Banana on fal ("just paste this prompt into Claude")

```
Add the design step. Everything goes through fal, using FAL_KEY from .env.

Upload the 6 room photos to fal storage. Send the room model JSON and the photos to Claude on fal (openrouter/router/vision, model anthropic/claude-sonnet-5). Ask it to plan 5 different interior styles for this room, following an optional brief from a "What do you want?" box (for example "office redesign"). For each style, Claude writes a prompt for Nano Banana.

Send each prompt to Nano Banana Pro on fal (fal-ai/nano-banana-pro/edit). The room photo I picked goes in as image 1, and any inspiration photos go in as style references.

Every prompt must say:
- keep the exact same camera view and framing;
- keep every wall, window, door and curtain exactly where it is, at the same size;
- never invent window area;
- size the furniture realistically for this room.

Add the real LiDAR measurements for that photo as a scale guide: ceiling height, distance to the facing wall, and the size and sill height of any window fully in view. The app writes these from the scan, not Claude.

Show the 5 restyles as cards so I can pick a favourite.
```

## 3. Kling tour on fal ("feed those images into Kling 3")

```
Add a "Make a drone tour" button under each restyle. When I tap it:

1. Restyle the room's other photos in the same style with Nano Banana Pro. Give it the other photo as image 1 and the restyle I picked as image 2. Tell it image 2 is the same room from another angle, so anything that appears in both images must match exactly. Keep the same view and framing, and keep the windows and doors as they are.

2. Send the restyle I picked to Kling 3 Pro on fal (fal-ai/kling-video/v3/pro/image-to-video) as the start image: 10 seconds, no audio. Pass the other restyled views as an element: one as the main image, up to 3 more as references. Then mention it in the prompt as @Element1 so Kling knows what the rest of the room looks like.

3. Have Claude look at the restyled views and write the tour prompt: one continuous, smooth drone move that starts on the picked view and keeps turning in one direction, past each wall in order, naming what's there. No cuts. Negative prompt: static camera, zoom only, cuts, warping, morphing, bending walls, people, text. Don't set an end image, because it makes Kling cut instead of flying there.

Play the finished tour on a loop in the card.
```

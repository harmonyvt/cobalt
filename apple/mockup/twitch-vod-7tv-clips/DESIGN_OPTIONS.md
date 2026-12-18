# Twitch replay and clipping

Open [the interactive comparison](index.html) offline. Both designs start at **1:14:19** in the same fictional broadcast. In the side-by-side view, each player runs independently. Choose **expand** for a larger layout and the device menu. Narrow windows show one design at a time. **Reset** returns both to the sample moment.

## Which interaction should lead?

| | A · Watch first | B · Clip first |
| --- | --- | --- |
| Best for | Watching a broadcast and catching an unexpected moment | Looking for highlights and cutting several clips |
| First action | **clip 30s** opens the editor immediately | Choose a chat peak, preview the suggested range, then **edit clip** |
| Starting range at 1:14:19 | 1:13:49–1:14:19, ending at the playhead | 1:13:59–1:14:29, with ten seconds for the reaction |
| Finding a moment | Tap an emote on the activity rail | Compare timestamps and counts on the peak cards |
| Precision | **range** opens a temporary filmstrip. Closing it frees space for chat. | The filmstrip stays visible. Drag either edge or adjust by one second. |
| Cost | Repeated trims take an extra tap, and quick capture can miss a late reaction. | Less chat fits on a phone. Expand chat to temporarily hide the trim controls. |

**Recommendation** — Start with A for normal viewing. Offer B when someone deliberately starts looking for clips. Preserve the playhead when changing layouts. The 20-second lead-in and 10-second reaction window are review assumptions. A useful test is whether a viewer can include the reaction without touching either handle.

## Review walkthrough

1. Select the channel or back arrow to browse broadcasts, highlights and uploads. Choose **open link** to compare watching from the supplied timestamp with saving the whole video.
2. Seek by selecting a chat timestamp. Scroll up during playback to hold your place, then choose **jump to playhead**. Tap a layered emote to inspect its base and zero-width modifier. The inspector explains that the cosmetics are current.
3. Choose **… → muted audio**. The coral strip marks the muted interval separately from chat activity. In A, open **range** to see the clip warning. Solid bars represent reviewed regions and dotted bars represent samples.
4. Set a range by dragging the gold handles, using the steppers, or tapping **in** and **out** at the playhead. **preview** loops the range. A manual trim stays fixed while you seek. Choosing a new peak makes a fresh suggestion.
5. Open the editor. Drag the source crop, switch between vertical and horizontal formats, and compare split, picture-in-picture and single framing. Scrub the preview with the chat overlay enabled and adjust its timing. **adjust range** reopens the selection.
6. Compare iPhone, Duo, tabletop, iPad and macOS. On a wide Duo, the peak cards sit beside the filmstrip. Tabletop places transport below the hinge. A wide desktop puts chat alongside the player.

Keyboard controls apply to the last active player. **J** and **L** seek ten seconds, **K** toggles playback, **[** and **]** mark boundaries, and **C** captures the previous 30 seconds.

## Prototype limits

Playback uses a still and a simulated clock. Channel data, chat, emotes, counts and coverage are illustrative. Timing, local resume within this session, selection, cropping, and chat filtering run in the browser. The clip preview subtracts the in-point from each included message timestamp. Connecting to Twitch, updating a 7TV account, casting, saving, rendering, and Studio delivery are simulated. Only the explicit 7tv.app link opens an external site.

<details>
<summary>Racing still and generation prompt</summary>

The built-in image generation tool created the original racing still. It is embedded as WebP in [index.html](index.html), so the demo needs no asset host.

Landscape, wide 16:9 single image for a fictional streamer's motorsports video frame. A gorgeous super-realistic high end racing simulator screenshot. Rear three-quarter chase-camera view of a single vivid vermilion-orange Japanese widebody 1990s sports coupe with four iconic round glowing ruby taillights, black racing wing, thin white angular stripe decals, speed-blurred dark racing wheels, fishtailing into the right hand bend on a winding mountain road. Dynamic composition, camera just behind it and modestly off to the left showing some of the car's right flank, the nose pointing to the right of the picture. Entire car clearly visible, centered horizontally, car occupies 42 percent of picture width in the middle lower half, bright tail lights at 60 percent frame height, clear space below the car. Sharp detail on car against subtle directional motion blur and puffs of tire smoke. Wet midnight-blue blacktop with a double yellow line and long glistening warm red reflections. On the right edge high-contrast white black chevrons on a guardrail suggesting the corner. Very dramatic and atmospheric layered violet blue alpine mountains, deep dark silhouetted pines at the edges with a wide sweeping valley opening up in the center distance, rich coral sunset breaking through wispy pink purple clouds, golden sun near horizon in left third. Cinematic vibrant colors, believable ray-traced lighting like a AAA racing game. No people, no border, no HUD, NO typography, no logos, no captions, no watermark, no split screen.

</details>

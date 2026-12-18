# Twitch replay · design review

**Start with A, Theater.** Keep one-tap capture and give chat the space previously occupied by the four pills. Borrow B’s counted peaks and previous/next controls for the existing Chat peaks sheet. If a viewer spends most of a replay reading chat, C is a useful expanded-chat option.

[Open the offline comparison](index.html). Select a heading to focus a design. The posture and state controls apply to all three players. The dashed frame reveals the Duo rail reservation. Reset returns to the same fictional broadcast at 1:14:19.

## Audit of build 231

Reviewed the screenshot description and the VOD, chat, range and live-stream views at `42d72cdb`. The loading, chat-state and label fixes on the other branch are outside this proposal.

- **Surface and identity.** The black stage meets a dynamic `CobaltColor.bg` in both the stacked page and chat. In light mode this produces a white lower half. The principal toolbar pairs dynamic text with a VOD badge over dark media. The actual broadcast title and context live in the wide footer. Keep the watch surface locally dark, pair the channel with the title, and let the replay clock identify the recording.
- **Density and reach.** A 52 pt timeline, four 34 pt pills, padding, dividers and a 36 pt chat header precede the first message. Single-line labels still compete for width. The transport also packs skip, clock, routing and playback together. Group actions by frequency, move quality into settings and replace chat temporarily while trimming.
- **Rail and seeking.** The page reads fold geometry, but the lower controls use 12 pt side padding. The 16 pt drag strip and 22 pt pins share that width. Keep the existing solid reviewed bars, dotted samples and peak data. Reserve the entire scrub target and storyboard bubble, including at the last second. Keep coral for copyright mutes regardless of progress, with an explicit warning in the selection.
- **Recovery.** The player can show retry while the rest of the page still looks actionable. A one-line chat error leaves little explanation in the body. Hide unusable transport, offer retry and past broadcasts, and keep drafts reachable. A chat-only failure keeps video, seeking and clipping available. For permanently absent chat, explain that no replay was saved and omit retry.

## What changes between directions

| Direction | Primary interaction | Tradeoff |
| --- | --- | --- |
| A · Theater | Grouped glass transport, quiet timeline, readable replay and a bottom dock with explicit Range and Clip 30s. | Familiar and fast. The dock costs roughly two chat lines and quality takes another tap. |
| B · Peak finder | Title and channel lead into a larger activity graph. Counts and previous/next navigate reactions before committing to a cut. | Strongest for scanning long broadcasts. Fewer messages fit and counts need collision handling at larger text sizes. |
| C · Chat first | A nearly clear stage and expandable chat sheet. Playback, scrubbing and quick capture share a bottom player. Hold scissors or choose Set clip range in the menu. | Most chat and least video obstruction. Shorter seek travel and a less obvious precision action. |

## Review path

1. Play, scroll back, jump to the playhead, tap a timestamp or inspect a layered emote. Scrub for a storyboard or tap an emote peak.
2. **Clip 30s** previews the editor handoff for 1:13:49–1:14:19 at the starting position. **Range** opens a temporary filmstrip. Drag gold handles, step by one second, loop, then try **Edit clip → Adjust range**. Seek into coral before opening Range to see the mute warning.
3. Switch to Duo unfolded. The player stays beside chat and the drawer takes the chat pane. Compare **Unavailable → Video and chat** with **Chat only**.

## Native handoff

- The 68 pt dashed reservation is illustrative. Use size class, measured safe areas, pane division and occlusion data. Reserve only the affected portrait rows and use a trailing gutter when unfolded. Keep one player and chat session across changes. Use `DuoSplit` for separate panes, `DuoMediaOverlay` for the HUD and a bottom safe-area inset for the dock. In tabletop, keep transport below the fold. Fullscreen can dismiss system chrome.
- Keep Back, Drafts and More in the system toolbar with SF Symbols, high survival priority for navigation and commit, and secondary actions in overflow. Preserve PiP, AirPlay, audio-only and external opening there or in playback settings. Allow vertical compression. Avoid device checks, orientation locks and nested navigation in arrangements.
- Use `MediaGlassGroup`, Clear Liquid Glass, edge vignettes, 44 pt control targets and the existing power fallback. Keep chat rows on a stable dark surface. At large text sizes collapse labels into named symbols, thin overlapping pins and expose every peak through the list. Check VoiceOver, reduced transparency, contrast and the end-of-track drag on hardware.

The HTML reuses the original Watch-First study’s embedded racing still and SVG art. Playback, messages, thumbnail crops, illustrative rail geometry and in-memory drafts are simulated. No Twitch connection, media export or system routing occurs. The CSS materials approximate native glass.

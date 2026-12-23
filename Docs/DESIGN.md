# Design

The look of Maestro PDF since 2026-12-19, taken from a reference image the owner supplied (a learning-plan dashboard).
It replaced the native facelift. Only the styling changed: screens, panels, tools, shortcuts and the order of things
are the same as before, and layout changes still need the owner's OK.

The reference shows light mode only. Dark mode here is our own extension of it.

A second reference the same day (a dark writing popover with coloured balls) set the feel of what floats: dark glass.
The owner liked the first look, so layout, fonts, icons and pastels stayed. Two owner decisions followed on 2026-12-19: no
glow around icons, and almost no gradient in icons, cards and controls. Keep new work close to flat.

## Where it lives

| File | Holds |
|---|---|
| `MaestroPDF/Design/Tokens.swift` | Sizes, fonts, colours, pastels, motion |
| `MaestroPDF/Design/Controls.swift` | Pill buttons, soft fields, pastel surfaces, `.appStyle()` |
| `MaestroPDF/Design/Glow.swift` | Icon grounds, dark glass, hairline edges, the trace of colour behind the frame |
| `MaestroPDF/Design/Components.swift` | Icon buttons, rows, chips, notices, search fields |
| `MaestroPDF/Design/LineIcons.swift` | Maps SF Symbol names to the bundled line icons |
| `MaestroPDF/Design/DialogScaffold.swift` | The frame every dialog uses |

Use these instead of writing colours, sizes or fonts in a feature file.

## Window

- The window is a black frame with a trace of colour in its corners and behind the current mode (`FrameBackdrop`). The
  top bar sits on it and always draws in dark colours.
- The content is one off-white card (`#F7F7F5`, dark `#1A1A1C`) with large rounded corners. Its top edge rises under
  the current mode (`ModeBump`).
- Side panels are light grey cards inside the content card. The right rail is a grey track with round buttons; the open
  panel's button is a black circle.
- Whatever floats over the document (tool strip, ⌘K, Find, selection actions, progress) is dark glass in both
  appearances: `.darkGlass(in:)` or `.floating(in:)`. The glass sits behind the content, because glass recolours text
  inside it, and a layer of ink keeps text at 4.5:1 over a white page. Never fade a glass surface; move or scale it.
- Tool icons are dark line icons on a very light, flat circle (`Orb`, the pastel's `ground`; owner decision,
  2026-12-19). In the tool strip the circle turns one step deeper under the pointer and for the current tool. A white ring marks the current tool.
- Dialogs have a barely visible wash of colour at the top (`PageLight`). The content card is always plain
  `Palette.window`, Home included, so it matches the rise under the current mode in light and dark (owner, 2026-12-19).
- Rows blur and fade out as they slide past the edge of All tools and ⌘K (`.dissolvesAtEdge()`).

## Colour

- Black is the accent: selected tabs, rows and main buttons. In dark mode it turns off-white.
- Seven pastels (`Pastel`): periwinkle, sky, pink, yellow, lilac, mint, cyan. A tool gets the pastel nearest to its
  colour in the engine's catalogue, so a tool looks the same everywhere.
- Pastels are the same in light and dark mode. What sits on one draws in light-mode colours (`.pastel(_:in:)`), so text
  stays dark.
- Blue (`Palette.marker`) outlines things on the page and marks panels that have content. A brighter version
  (`Palette.glow`) outlines selected text and the focused field, without a blur.
- `Pastel.tone(_:)` deepens a pastel towards its saturated `core`. Cards run from 0.08 to 0: a trace of
  shading, nothing more. Selected rows, tabs and main buttons are plain `Palette.accent`.
- Comment cards are quiet: `pastelWash` puts 30% of the pastel over white, or over the dark card grey in dark mode
  with light text. The small type circle keeps the pastel's `ground`, so comment types still differ.
- Shadows are neutral, never coloured. Cards get one only under the pointer.
- Colours to pick are shown flat and exact (`ColorOrb`).
- Don't rely on colour alone for a state; add an icon, a ring or text.

## Type

Plus Jakarta Sans (SIL OFL 1.1) in four weights, bundled in `Resources/Fonts`. The font in the reference looks like
Gilroy, which is commercial. Use the named styles in `Typography`, or `Font.app(size, weight)`.

Headings on Home carry an emoji. Emoji go nowhere else, and never in onboarding.

## Icons

Lucide (ISC), compiled to symbol sets by `Scripts/generate-symbols.swift` from `assets/icons`. Write
`Image(icon: "printer")` or `Label("Print", icon: "printer")` with the SF Symbol name. `LineIcons` finds the Lucide icon
and falls back to the SF Symbol if there is none. To add one, put its SVG in `assets/icons`, run the script, and add the
name to the map. `everyLineIconExists` checks them.

Menus, the menu bar and system panels keep the system's icons and font.

## Not restyled

The About window (`MaclovingAbout`), the onboarding layout (`MaclovingOnboarding`) and the app icon.

## Checking it

`DesignTests` covers the icons, fonts, text contrast (dark glass included) and pastels. This draws the windows offscreen and never takes focus:

```bash
TEST_RUNNER_HOME_SNAPSHOTS=/tmp/shots make test
```

`TEST_RUNNER_DIALOG_SNAPSHOTS=/tmp/dialogs` adds every dialog and the onboarding pages, but it **activates the app**
(`DialogSnapshots.render` and MaclovingKit's `writeSnapshots`) and can take focus from whoever is using the Mac. Ask the
owner first.

Glass shows as plain tint in these renders, without its blur. Switches look grey and pages are often blank, because the offscreen window is never active and the pages
haven't been drawn yet.

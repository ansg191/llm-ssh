# LLM SSH — iOS app icon (Concept A, "Prompt")

## What's here

```
AppIcon.appiconset/          Drop-in Xcode asset catalog icon set
  AppIcon-1024.png           Default (Any appearance): 1024×1024, sRGB, opaque, square
  AppIcon-1024-dark.png      Dark appearance: glow foreground on transparent background
  AppIcon-1024-tinted.png    Tinted appearance: grayscale + alpha (the system applies the tint)
  Contents.json              Single-size universal iOS entry with Any / Dark / Tinted
IconComposer-layers/         Clean layers for building a Liquid Glass .icon in Icon Composer
  0-background.svg/.png      Full-bleed opaque background (gradient + lens rings)
  1-ring.svg/.png            Ring
  2-prompt.svg/.png          Chevron + cursor
  3-streak.svg/.png          Entry streak
source/
  AppIcon-master.svg         The full glow icon as vector (square, unmasked)
  AppIcon-foreground.svg     Glow foreground only (basis of dark and tinted)
  Glyph-dark.svg / Glyph-light.svg   Flat glyph for in-app, favicon or tray use
```

Every PNG is 1024×1024 and square. iOS applies the rounded-corner mask itself, so no corners are baked in.

## Option 1: asset catalog (works with every Xcode)

1. In Xcode, open `Assets.xcassets` and delete the empty `AppIcon` set.
2. Drag the `AppIcon.appiconset` folder into `Assets.xcassets`.
3. Under Target ▸ General ▸ App Icons, make sure the app icon set name is `AppIcon`.

Xcode generates all the smaller sizes from the 1024 image. On iOS 26 and later, the system splits a flat bitmap into layers itself and adds Liquid Glass. It may not apply glass to thin lines like these.

## Option 2: Icon Composer (recommended for iOS 26+)

Icon Composer comes with Xcode (or download it from developer.apple.com/icon-composer).

1. Create a new icon and save it as `AppIcon.icon`.
2. Set the background to the `0-background.svg` layer, or use a solid or gradient fill (about `#081529` to `#02050b`).
3. Drag in `1-ring.svg`, `2-prompt.svg` and `3-streak.svg`. Put the ring in one group and the prompt and streak in another, so you can tune glass per group.
4. Tint the foreground pale blue (`#f4f9ff` to `#8fbaff`) and set up the Dark, Clear and Tinted appearances.
5. Add `AppIcon.icon` to the Xcode project and set it as the app icon. Keep `AppIcon.appiconset` too if you support iOS 18 or earlier.

The layers have no glow or bloom baked in. Apple's guidelines say to let the system add highlights and glass. The baked glow look lives in the asset-catalog PNGs.

The `.icon` bundle itself isn't included because it has to be saved from Icon Composer on a Mac.

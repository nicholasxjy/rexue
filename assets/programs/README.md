# Rex program icons

Original program and agent artwork exported from Rex Beta 0.1.0 (1875), installed at `Rex Beta.app/Contents/Resources/SuperBlockIcons_SuperBlockIcons.bundle` on 2026-11-08. `shell.png` is the app's `SettingsIconTerminal` asset, used by the native picker for Zsh and unknown programs; it was also verified unchanged against Rex Beta 0.1.0 (1880). Asset names are `block-glyph-NAME`; the PNGs retain Rex’s artwork and are rasterized at 48×48 for terminal display. A small neutral backplate preserves the contrast of white and black artwork on selected and unselected rows. Artwork and product marks belong to their respective owners; the repository’s code license does not relicense these assets.

The binary embeds these files and does not need the app bundle, Swift or network access at runtime. Refresh the files on macOS with:

```sh
swift scripts/extract_rex_icons.swift '/Applications/Rex Beta.app/Contents/Resources/SuperBlockIcons_SuperBlockIcons.bundle' assets/programs
```

The exporter reads the enclosing Rex app bundle for the default terminal icon as well as the program icon bundle. Keep the sorted inventory in `src/icons.rs` in sync when Rex adds or removes assets. Unit tests check PNG dimensions, names and terminal placeholder width.

## Agent artwork

The refresh command above writes Rex artwork to `assets/programs/`, including its native `antigravity.png`. The agent picker artwork lives in `assets/agents/` outside that refresh directory.

- `assets/agents/aider.png` uses the 48×48 frame of the official Aider website favicon (Apache-2.0). Rexue converted it from ICO to PNG with identical pixels. [Pinned Aider favicon](https://github.com/Aider-AI/aider/blob/5dc9490bb35f9729ef2c95d00a19ccd30c26339c/aider/website/assets/icons/favicon.ico) · [Aider license](https://github.com/Aider-AI/aider/blob/5dc9490bb35f9729ef2c95d00a19ccd30c26339c/LICENSE.txt)
- `assets/agents/antigravity.png` uses LobeHub's multicolor Antigravity mark (MIT). [Pinned siu-project SVG](https://github.com/nicholasxjy/siu-project/blob/634ae5d5422784fa9d649ee75115910af9b78136/resources/agents/antigravity.svg) · [LobeHub source SVG](https://github.com/lobehub/lobe-icons/blob/ea434b96e75813517b377825e01c0df61dee8836/packages/static-svg/icons/antigravity-color.svg)
- `assets/agents/claude-code.png` uses LobeHub's Claude Code mascot (MIT). [Pinned siu-project SVG](https://github.com/nicholasxjy/siu-project/blob/634ae5d5422784fa9d649ee75115910af9b78136/resources/agents/claudecode.svg) · [LobeHub source SVG](https://github.com/lobehub/lobe-icons/blob/ea434b96e75813517b377825e01c0df61dee8836/packages/static-svg/icons/claudecode-color.svg)

The two LobeHub marks were rasterized with `rsvg-convert` and centered at up to 40×40 on 48×48 light neutral tiles (`#f9f9f9`) with 7px corner radii. [LobeHub license](https://github.com/lobehub/lobe-icons/blob/ea434b96e75813517b377825e01c0df61dee8836/LICENSE) · [Bundled third-party license texts](../../THIRD_PARTY_LICENSES)

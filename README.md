# DeXeF

<p style="text-align:center;">
  <a href="https://apps.apple.com/us/app/dexef/id6781488401?mt=12">
    <img class="appstore-badge" alt="Download DeXeF on the App Store" src="https://twarge.com/img/app-store-badge.svg">
  </a>
</p>

DeXeF views DXF files on Apple devices. Open a drawing and pan, zoom, and read off coordinates against a reference grid, with every layer just a toggle away. On macOS, DeXeF also provides Quick Look previews and Finder thumbnails, so you can peek at a DXF file without opening the app.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/DeXeF-macOS-dark.avif">
  <img src="docs/screenshots/DeXeF-macOS.avif" alt="DeXeF on macOS">
</picture>

There are many DXF viewers on the App Store, but all of them are terrible and cost too much. This one is free, and hopefully broadly functional.

Open the sidebar to see the drawing's layers and control their visibility.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/DeXeF-macOS-Detail-dark.avif">
  <img src="docs/screenshots/DeXeF-macOS-Detail.avif" alt="DeXeF's layer sidebar on macOS">
</picture>

A readout in the corner tracks the pointer's coordinates and the current grid spacing. Select two vertices or a line to get a distance measurement.

## iPad

The same viewer runs on iPad, filling the screen and responding to touch. Drag to pan, pinch to zoom, and toggle layers from the sidebar; the coordinate and grid readout stays tucked in the corner.

![DeXeF on iPad](docs/screenshots/DeXeF-iPad.avif)

## iPhone

It fits on iPhone, too. The drawing fills the screen edge to edge, the grid readout sits along the bottom, and the layer list is a tap away.

<div style="max-width:20em; margin:1.5em auto;">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/DeXeF-iPhone-dark.avif">
    <img src="docs/screenshots/DeXeF-iPhone.avif" alt="DeXeF on iPhone showing a DXF drawing filling the screen">
  </picture>
</div>

## Support

Please discuss and register issues on [GitHub](https://github.com/twarge/dexef/issues).

To build DeXeF or work on it, see [docs/development.md](https://github.com/twarge/dexef/blob/main/docs/development.md).

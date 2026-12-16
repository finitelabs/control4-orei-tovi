# DriverCentral images

Marketing images for the OREI ToVi listing (DriverCentral product 1049). Each banner and photo is an HTML page rendered to PNG, and the rendered PNGs sit next to their sources. The product card comes from `make icons`.

| Path | Size | Used for |
| --- | --- | --- |
| `banners/spotlight-4096x848` | 4096x848 | DriverCentral homepage spotlight banner (emailed to DriverCentral, not uploaded) |
| `banners/launch-post-2400x1200` | 2400x1200 | Launch posts (c4forums, Reddit, Discord) |
| `banners/facts-strip-1200x68` | 1200x68 | The first image in the listing's description: four facts in a row, three-quarters of the width, on a transparent background. Put it in a plain paragraph in the description, not a heading, which adds its own spacing |
| `product-card-300x300.png` | 300x300 | The listing's product card, written by `make icons` from `resources/Driver Icons.sketch` |

`assets/` holds what the pages share: the Finite Labs logo, `scene.js`, which draws the banners' art, and the ToVi logo as `brand-mark.png`: OREI's own TOVI_Logo_Red.png (https://www.orei.com/cdn/shop/files/TOVI_Logo_Red.png, the logo on https://www.orei.com/pages/tovi-by-orei-av-over-ip), used unchanged. The icons in `resources/Driver Icons.sketch` use the same file, made square with transparent rows. The docs header in the same file pairs the ToVi logo with OREI's company logo (https://www.orei.com/cdn/shop/files/OREI_Logo_89dc7c5e-0634-4742-98a3-b9949f2b451b.png), also used unchanged. OREI publishes no brand kit and no white ToVi mark, so the icons and cards put the red mark on a light tile. Its terms of service (https://www.orei.com/policies/terms-of-service) reserve its marks.

The banners' art is `matrix`: sources routed through the logo to screens, set on each banner's `<svg class="scene">`. The template's DriverCentral README lists the styles, and the headline, chips and subtitle shrink until they end clear of the art.

## Rendering

```bash
resources/drivercentral/render.sh
```

This needs Google Chrome, python3 and a network connection (the pages load Inter from Google Fonts). It renders the banners and photos at 2x, and the facts strip at 1x, the size DriverCentral shows it, and overwrites the PNGs. Pass a directory to render somewhere else instead.

`render.sh` saves each page once the page sets `document.body.dataset.ready`, which every page does when its layout is done. A new page has to set it too, or it times out.

Chrome sometimes hangs on a page. After 60 seconds on one page, `render.sh` stops Chrome and fails, naming the page; run it again. `RENDER_TIMEOUT` sets the limit in seconds.

Every page takes its accent, `--accent`, from the repo's `primary_color`. The banners and the photo frame glow in `--glow`, which is the accent unless the page sets a lighter tint for a dark brand color. The facts strip shrinks its type until four longer facts fit.

## Listing photos

Every photo is `photos/frame.html` around one screenshot from `photos/sources/`. Each line of `photos/photos.txt` is `<output name>|<query>`, and the query sets the fields below; lines starting with `#` are skipped. `crop`, `end` and `tail` are pixels of the screenshot scaled to the card's 880 px width.

- `t`, `s`: the title and subtitle.
- `img`: the screenshot in `photos/sources/`.
- `crop`: pixels cut from the top of the screenshot.
- `end`: the height kept fully visible below `crop`.
- `tail`: extra rows under `end` that fade out, for a list that continues; `bg` is the fade color and `more` the text over it.
- `fit=1`: scale the whole screenshot to fit instead.

The DriverCentral viewer hides about the bottom 15% of a square photo until the popup is scrolled, so the frame keeps everything above that line (`SAFE` in `frame.html`).

Take the screenshots from the DriverCentral build, never from the source pages, with demo data that is plainly fictional (a made-up vendor and model, a locally administered address). Retake a screenshot when the view it shows changes, then rerender.

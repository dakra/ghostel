# Vendored stb image helpers

Each header contains its upstream license (MIT or public domain).

- `stb_image.h`: existing PNG decoder, v2.30.
- `stb_image_resize2.h`: v2.51, from
  <https://github.com/nothings/stb_image_resize/blob/a4f303e34a92d1410d510cbe85a1781ce4b8c9fd/stb_image_resize2.h>.
  Output subrects let row bands share the full placement's sampling transform.
  The two `GHOSTEL PATCH` markers identify changes that avoid computing output
  addresses when writing via a callback without a backing output image.
- `stb_image_write.h`: v1.16, from
  <https://github.com/nothings/stb/blob/d14d46f6b44456eb88beac58cba833a4135d4c89/stb_image_write.h>.
  Patched to free compressed data if the final PNG allocation fails. Its
  `STBIW_ZLIB_COMPRESS` hook uses Zig's standard-library compressor so allocation
  failures return an encoding error rather than aborting the process.

The implementations are compiled in `src/stb_image.c`. No system image
processing library or runtime dependency is required.

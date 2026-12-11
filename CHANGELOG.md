# Change Log

All notable changes to this project will be documented in this file.
See [Conventional Commits](https://conventionalcommits.org) for commit guidelines.

## 2026-12-11

### Changes

---

Packages with breaking changes:

 - There are no breaking changes in this release.

Packages with other changes:

 - [`vector_rasterizer` - `v0.2.2`](#vector_rasterizer---v022)

---

#### `vector_rasterizer` - `v0.2.2`

 - **FIX**: Restore the pub.dev SDK label and clean up the docs ([#23](https://github.com/bluefireteam/vector_rasterizer/issues/23)). ([ae02fff3](https://github.com/bluefireteam/vector_rasterizer/commit/ae02fff3157323b1f323b7b9ea0a51abf9a1bb6f))

## 0.2.2

 - **FIX**: Restore the pub.dev SDK label and clean up the docs ([#23](https://github.com/bluefireteam/vector_rasterizer/issues/23)). ([ae02fff3](https://github.com/bluefireteam/vector_rasterizer/commit/ae02fff3157323b1f323b7b9ea0a51abf9a1bb6f))


## 2026-12-05

### Changes

---

Packages with breaking changes:

 - There are no breaking changes in this release.

Packages with other changes:

 - [`vector_rasterizer` - `v0.2.1`](#vector_rasterizer---v021)

---

#### `vector_rasterizer` - `v0.2.1`

 - **FIX**: Revert native_toolchain_c to 0.19.3 ([#21](https://github.com/bluefireteam/vector_rasterizer/issues/21)). ([a9aaa79a](https://github.com/bluefireteam/vector_rasterizer/commit/a9aaa79a4ca23117eb5be45ef73bd6d302a807a7))

## 0.2.1

 - **FIX**: Revert native_toolchain_c to 0.19.3 ([#21](https://github.com/bluefireteam/vector_rasterizer/issues/21)). ([a9aaa79a](https://github.com/bluefireteam/vector_rasterizer/commit/a9aaa79a4ca23117eb5be45ef73bd6d302a807a7))

## 2026-12-05

### Changes

---

Packages with breaking changes:

 - [`vector_rasterizer` - `v0.2.0`](#vector_rasterizer---v020)

Packages with other changes:

 - There are no other changes in this release.

---

#### `vector_rasterizer` - `v0.2.0`

 - **FIX**: Depend on vector_rasterizer by path in the example ([#19](https://github.com/bluefireteam/vector_rasterizer/issues/19)). ([8344332d](https://github.com/bluefireteam/vector_rasterizer/commit/8344332d17f7204dc2eae5edc6e9b9fec8204423))
 - **FIX**: Declare all supported platforms for pub.dev ([#18](https://github.com/bluefireteam/vector_rasterizer/issues/18)). ([5268338d](https://github.com/bluefireteam/vector_rasterizer/commit/5268338d28b45d38d70329a08691b4edbbafc9ca))
 - **FIX**: Read compact arc flags in the core's SVG parser ([#16](https://github.com/bluefireteam/vector_rasterizer/issues/16)). ([d3995143](https://github.com/bluefireteam/vector_rasterizer/commit/d3995143d10238e172cb84c60c8f937fe98b61f6))
 - **FIX**: Keep a path's other paint when one paints a pattern ([#15](https://github.com/bluefireteam/vector_rasterizer/issues/15)). ([ecf4ab10](https://github.com/bluefireteam/vector_rasterizer/commit/ecf4ab10981781667a92b1f3bf0147eaa21886e3))
 - **FIX**: Fix lints reported on the minimum Flutter version ([#3](https://github.com/bluefireteam/vector_rasterizer/issues/3)). ([e2760d59](https://github.com/bluefireteam/vector_rasterizer/commit/e2760d59fb929a3bbc7d3bc68edb4b16b6ed4ba5))
 - **BREAKING** **FIX**: Require at least 2 slots ([#14](https://github.com/bluefireteam/vector_rasterizer/issues/14)). ([ee971904](https://github.com/bluefireteam/vector_rasterizer/commit/ee97190472deb10bdf418c5cf58db8f4d22191b9))

## 0.2.0

> Note: This release has breaking changes.

 - **FIX**: Depend on vector_rasterizer by path in the example ([#19](https://github.com/bluefireteam/vector_rasterizer/issues/19)). ([8344332d](https://github.com/bluefireteam/vector_rasterizer/commit/8344332d17f7204dc2eae5edc6e9b9fec8204423))
 - **FIX**: Declare all supported platforms for pub.dev ([#18](https://github.com/bluefireteam/vector_rasterizer/issues/18)). ([5268338d](https://github.com/bluefireteam/vector_rasterizer/commit/5268338d28b45d38d70329a08691b4edbbafc9ca))
 - **FIX**: Read compact arc flags in the core's SVG parser ([#16](https://github.com/bluefireteam/vector_rasterizer/issues/16)). ([d3995143](https://github.com/bluefireteam/vector_rasterizer/commit/d3995143d10238e172cb84c60c8f937fe98b61f6))
 - **FIX**: Keep a path's other paint when one paints a pattern ([#15](https://github.com/bluefireteam/vector_rasterizer/issues/15)). ([ecf4ab10](https://github.com/bluefireteam/vector_rasterizer/commit/ecf4ab10981781667a92b1f3bf0147eaa21886e3))
 - **FIX**: Fix lints reported on the minimum Flutter version ([#3](https://github.com/bluefireteam/vector_rasterizer/issues/3)). ([e2760d59](https://github.com/bluefireteam/vector_rasterizer/commit/e2760d59fb929a3bbc7d3bc68edb4b16b6ed4ba5))
 - **BREAKING** **FIX**: Require at least 2 slots ([#14](https://github.com/bluefireteam/vector_rasterizer/issues/14)). ([ee971904](https://github.com/bluefireteam/vector_rasterizer/commit/ee97190472deb10bdf418c5cf58db8f4d22191b9))

# Changelog

## 0.1.0

- First version as vector_rasterizer. It was rasterizer_gpu, in
  [rasterizer_flutter](https://github.com/adario/rasterizer_flutter), whose
  `rasterizer_gpu/CHANGELOG.md` has its history. The public types are renamed
  from `Rasterizer*` to `VectorRasterizer*`: `RasterizerGpu` is now
  `VectorRasterizer`, and `RasterizerGpuBackend` is
  `VectorRasterizerBackendState`. `SvgOutline` keeps its name.

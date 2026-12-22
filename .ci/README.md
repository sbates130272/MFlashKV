# CI for the fork

This branch is upstream's `main` plus the CI in `.ci/` and `.github/`. It is `main-ci` in
`sbates130272/MFlashKV` and `main-amd` in `AMD-Ecosystem/MFlashKV`; "the CI branch" below is the
one the repository has. Nothing here is meant for upstream.

| Branch | Contents |
| --- | --- |
| `main` | Mirror of `MiniMax-AI/MFlashKV` `main` |
| `main-ci` or `main-amd` | `main` plus this CI. Changes arrive by pull request |
| `for-upstream/*` | Work proposed upstream, each branch based on `main` and holding no CI files |

## What runs

`.github/workflows/ci.yml` resolves `.github/ci-refs.txt` (upstream's `main` and this
repository's `for-upstream/*` branches) to the commits they are at, and runs five jobs for each,
plus two jobs that do not depend on the branch.

| Job | Where | What |
| --- | --- | --- |
| `lint` | Runner | `.ci/lint.sh`: what the branch adds to upstream's `main`, and nothing upstream already holds. codespell on the added lines and on the commit messages, `git diff --check`, a `Signed-off-by` on every commit, no subject over 72 characters. clang-format on the changed lines is reported as a warning, never a failure: upstream's own files do not follow its `.clang-format`. Upstream's `main` adds nothing to itself and records a skip |
| `build` | `rocm/dev-ubuntu-24.04` 7.2.4 container | `.ci/build.sh`: the SSD target for `TRANSPORT=verbs` (in-tree RDMA headers) and `TRANSPORT=none` against Ubuntu 24.04's kernel headers; where the branch has `src/hip`, for each architecture of `HIP_ARCHS` (gfx90a, gfx942, gfx950 and gfx1250): rocm-xio and the HIP library and examples, the build of local links alone (`make hip-local`) and the HIP PureLRU (`make lru-hip`) where the branch has them. Each of those builds that passes is packed; see [Packages](#packages) |
| `guest` | A guest of qemu-tool's `storage` fleet, booted by [qemu-tool-action](https://github.com/sbates130272/qemu-tool-action) | `.ci/guest-target.sh` on the fleet's server guest (Linux 7.2, an emulated RDMA NIC, 24 QEMU NVMe controllers): build the target for that kernel, take over one controller, export a queue endpoint on the NIC, stop, unload, and check that the native driver gets the controller back with its data unchanged |
| `gpu-nvme` | The client guest of that fleet, with the device servers of [GPU jobs](#gpu-jobs) | `.ci/guest-gpu.sh nvme`: build rocm-xio and the HIP backend for the guest's emulated gfx1250, give the `TRANSPORT=none` target the guest's QEMU NVMe, and have GPU kernels write a block, read it back and run a short read benchmark on one link; then check that the native driver gets the controller back |
| `gpu-rdma` | Both guests of that fleet, same device servers | `.ci/guest-gpu.sh rdma-client` and `rdma-server` set the guests up, then `.ci/rdma-test.sh` on the runner: a GPU kernel on the client writes a block over RDMA to the `TRANSPORT=verbs` target on the server, another reads it back, and the two are compared |
| `lint-ci` | Runner, once per run | `.ci/lint-ci.sh`: the CI itself. `bash -n` and shellcheck on `.ci/*.sh`, actionlint (which also shellchecks each step's script) and yamllint on `.github/`, codespell on both, and that git can read each of `.ci/patches/` |
| `fleet` | The `storage` fleet as qemu-tool ships it, once per run | qemu-tool's own tests of the fleet (`operation: test`): NVMe-oF, NFS over RDMA and the object store. Nothing of MFlashKV's; it says whether the fleet the other jobs stand on works on the runner. Advisory: it does not fail the run, because those tests refuse to build ROCm/hipObject's `develop` at any commit but the one qemu-minimal pins, and so fail whenever that branch moves |

Each job writes a table of its steps to the run's summary and uploads its logs.

A branch whose target has no `vendors` parameter cannot take over QEMU's NVMe, so its `guest`
job records a skip and boots nothing. That is every branch but
`for-upstream/feat/hip-nvme-direct` today. The GPU jobs skip a branch the same way when it lacks
the examples or the target they run.

## GPU jobs

A GPU kernel that drives an SSD or a NIC stores to that device's doorbell register. In the
fleet the GPU, the NIC and the NVMe are three devices of one QEMU, the first two served by
rocjitsu and rocm-ernic over vfio-user, and the store gets through only with:

- a QEMU with `vfio-user-pci.x-peer-mmio` (`sbates130272/qemu`, branch
  `feat/vfio-user-peer-mmio-master`), run with `-global vfio-user-pci.x-peer-mmio=on`;
- a rocjitsu and a rocm-ernic that send a register store to another device's BAR as
  `VFIO_USER_DMA_WRITE` (`ROCm/rocm-systems` branch
  `users/stebates/rocjitsu-peer-register-store`, `ROCm/rocm-ernic` branch
  `users/stebates/dma-register-store-by-message`).

The storage fleet of `QEMU_MINIMAL_REF` does not pin those, so the workflow names them itself, in
`QEMU_IMAGE`, `ROCJITSU_IMAGE` and `ERNIC_IMAGE`: the `20261209.gf1eefd7` build of
batesste-ci-images, on GHCR. The three have to be images of one build (qemu-tool refuses a fleet
whose three tags do not share a build stamp), by tag or by `tag@sha256:digest`. `SPDK_IMAGE`
names the SPDK of the same build: the fleet's own SPDK was built against an older libvfio-user
than that QEMU, and qemu-tool refuses a fleet whose QEMU and device servers differ in it. **If
any of the four contains `PLACEHOLDER`, `gpu-nvme` and `gpu-rdma` are skipped** and the run's
summary says so; that is how to switch them off. To try another set without committing it:

```sh
gh workflow run ci.yml --ref CI_BRANCH -f qemu-image=... -f rocjitsu-image=... \
  -f ernic-image=... -f spdk-image=...
```

The jobs layer six elements on the `storage` flavor: the four image references,
`vm-nvme-vram: false` (the client's NVMe is a plain QEMU device, reached through x-peer-mmio),
and the `-global` above in `vm-qemu-args`.

Things the guest side works around, all in `.ci/guest-gpu.sh`:

- The guests build rocm-xio at `ROCM_XIO_GUEST_REF`, which does not run on gfx1250 as it is;
  `.ci/patches/rocm-xio-gfx1250.patch` is applied to it. rocm-xio's `main` has since taken both
  of the patch's changes for gfx1250, but not for `gfx1250-strict`, which defines
  `__gfx1250_strict__` and not `__gfx1250__`. Moving the guests to `ROCM_XIO_REF` and dropping
  the patch needs that settled, and a run of the GPU jobs.
- Code is built for `gfx1250-strict` and run with `HSA_DISABLE_GFX12_STRICT=0`, which is what
  the emulated GPU's stepping needs.
- The emulated NIC is an ionic RDMA device, version 1 firmware. rocm-xio is built with that
  provider alone, and the examples run against rocm-xio's own build of rdma-core, whose ionic
  provider has the direct-verbs entry points.

**One link at a time.** QEMU's vfio-user client has no second socket for server-to-client
commands (nutanix/libvfio-user#279), so a doorbell store and a command from QEMU can cross on
the one socket, which ends the GPU's session. Two GPU kernels ringing doorbells concurrently
lose it within seconds; one is reliable. The benchmark therefore runs one link (`BENCH_LINKS`),
and each GPU job ends with `.ci/collisions.sh`, which fails the job if the GPU or NIC servers
logged the signs of a collision.

## Packages

The `build` job packs each build of the HIP backend that passes, and uploads them as the
artifact `packages-SLUG` of the run, one per branch, kept for 30 days:

| Tarball | Holds |
| --- | --- |
| `mflashkv-hip-ARCH.tar.gz` | `libmflashkv_hip.a`, the examples, and the `librocm-xio.a` they were linked with: an application links both, with `hipcc --hip-link -fgpu-rdc` |
| `mflashkv-hip-local-ARCH.tar.gz` | The same from `make hip-local`: local NVMe links alone, no rocm-xio |
| `mflashkv-lru-hip-ARCH.tar.gz` | `libmflashkv_lru_hip.a` and its test |

Each also holds the tree's `include/`, its `LICENSE`, and a `MANIFEST` that names the branch
and commit, the architecture, the HIP version and the rocm-xio commit and providers. The
artifact has a `SHA256SUMS` of its tarballs, which the run's summary repeats.

One tarball is for one architecture. rocm-xio settles some things for the whole of a build from
the architecture it is given (the SDMA packet format, for one), so a library for gfx942 and
gfx1250 at once would be wrong for one of them.

The packages are built against rocm-xio at `ROCM_XIO_REF`, which is later than the commit
upstream's README names: at `7c40284` the examples do not link for gfx1250
(`LLVM ERROR: Cannot select: intrinsic %llvm.amdgcn.s.waitcnt`). The programs need the ROCm
they were built with, the container's, and none has been run on the GPU it is for.

## When it runs

- **Nightly**, if the repository variable `CI_NIGHTLY_ENABLED` is `true`. GitHub runs schedules
  from the default branch only, so the CI branch has to be the repository's default branch.
- **By hand**: `gh workflow run ci.yml --ref CI_BRANCH`.
- **On a pull request into `main-ci` or `main-amd`** that touches `.ci/` or `.github/`.

Actions are off in a new fork until someone with admin rights on it turns them on, in the
repository's Actions tab.

A push to a `for-upstream/*` branch starts nothing, because those branches do not hold the
workflow file.

## Not covered

- **Concurrent links, queues or data in GPU memory, and real hardware.** The GPU jobs run one
  link, with queues and data in host memory, on emulated devices; the architectures of
  `HIP_ARCHS` are built and packed but never run.
- **CUDA, Ascend and the OFED build of the target.**

## Pins

`ROCM_XIO_REF`, `ROCM_XIO_GUEST_REF`, `QEMU_MINIMAL_REF`, `QEMU_IMAGE`, `ROCJITSU_IMAGE`,
`ERNIC_IMAGE` and `SPDK_IMAGE` in the workflow, the container digest, the linters by version (actionlint also by checksum), and the
actions by commit. `.github/dependabot.yml` proposes updates of the actions, weekly, as pull
requests into `main-ci`; Dependabot reads that file from the default branch only. The fleet's other images are the ones
qemu-tool's `storage` flavor pins.

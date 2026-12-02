# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

**OMMR4all-deploy** is the deployment orchestration repository for OMMR4all (Optical Music Recognition for All), a web platform for OMR. It wires together a Django REST API backend, an Angular frontend, and several Python ML modules via Git submodules.

## Repository Structure

All major components live under `modules/` as Git submodules:

- `modules/ommr4all-server/` — Django 5.2 backend (Python 3.12+), the core application
- `modules/ommr4all-client/` — Angular 21 frontend SPA
- `modules/ommr4all-line-detection/` — ML module for staff line detection
- `modules/ommr4all-layout-analysis/` — ML module for page layout analysis
- `modules/ommr4all-page-segmentation/` — ML module (excluded from uv workspace)
- `modules/calamari/` / `modules/nautilus/` — external OCR/OMR libraries

Deployment logic lives in `ommr4all-deploy/`:
- `deploy.py` / `deploy/run_deploy.py` — full production deploy (builds client, configures Django, restarts Apache2)
- `test.py` / `test/run_test.py` — CI test runner (sets up venv, runs migrations, runs Django tests)

## Development Setup

### Backend (Django server)

```bash
cd modules/ommr4all-server

# Install dependencies
uv sync                          # from repo root — installs all workspace packages
# The root `pyproject.toml` + `uv.lock` are the only source of truth. The legacy
# `modules/ommr4all-server/requirements.txt` and the per-submodule `uv.lock` were
# removed: nothing installed from them (deploy/test run `uv sync --locked` with cwd
# = repo root), but Dependabot scanned them and reported each advisory three times.
# Re-run `uv lock` and commit it after changing any pyproject.
#
# Dependency floors, not `==` pins: an exact pin is invisible to `uv lock --upgrade`,
# which is how django sat on 5.2.0 through 35 advisories. Django stays on the 5.2 LTS
# series (`>=5.2.19,<6`); opencv is held below 5 until the cv2 major gets its own pass.

# Apply migrations
python manage.py migrate

# Run development server
python manage.py runserver
```

### Frontend (Angular client)

```bash
cd modules/ommr4all-client

npm install

# Serve in dev mode (English)
npm start                   # ng serve

# Serve German locale
npm run start-de

# Production build (English + German)
npm run build-prod
```

## Running Tests

All test commands run from the Django server module:

```bash
cd modules/ommr4all-server

# Run all tests
python manage.py test

# Run a single test module
python manage.py test tests.test_restapi

# Run a single test class
python manage.py test tests.test_restapi.GenericTests

# Run a single test method
python manage.py test tests.test_restapi.GenericTests.test_ping
```

Test fixtures and storage live in `modules/ommr4all-server/tests/storage/` and `tests/raw_storage/`.

## Linting

```bash
# Frontend
cd modules/ommr4all-client
npm run lint                 # ng lint

# Backend — no linter is configured; check pyproject.toml if one is added
```

## CI/CD Pipeline (`.gitlab-ci.yml`)

Three environments map to three deployment paths:

| Branch/Tag | Test | Deploy | Runner tag |
|---|---|---|---|
| `dev` | `python3 ommr4all-deploy/test.py` | — | `deployment-master` |
| `master` | same | `python3 ommr4all-deploy/deploy.py` | `deployment-master` |
| version tag | same | `python3 ommr4all-deploy/deploy.py --gpu` | `deployment-production` |

## Docker

```bash
# Build and start (creates .env from .env.example on first run)
./start.sh                # --gpu for GPU passthrough, --no-cache for full rebuild, --stop to stop
                          # --gpu-cuda / --gpu-legacy pick another torch build (see the table below)

# Configuration lives in .env: PORT, STORAGE, DB_DIR, DB_NAME, DJANGO_SUPERUSER_*, LLM keys,
# DJANGO_SECRET_KEY (see below), DEFAULT_MODELS_DIR / MODEL_CACHE_DIR (volumes),
# OMMR4ALL_TRUST_PROXY_HEADERS / OMMR4ALL_CSRF_TRUSTED_ORIGINS,
# OMMR4ALL_DATASET_MEMORY_BUDGET_MB / OMMR4ALL_DATASET_CACHE_DIR (see Key Architecture Notes)

# Create superuser manually (automatic on first start when DJANGO_SUPERUSER_* is set in .env)
docker compose exec web /opt/ommr4all/ommr4all-deploy-venv/bin/python \
  /opt/ommr4all/ommr4all-deploy/modules/ommr4all-server/manage.py createsuperuser
```

The image is `uniwue/ommr4all`, built from the **local checkout** (heavy paths excluded via `.dockerignore`), exposes port 8001, mounts storage at `${STORAGE}:/opt/ommr4all/storage` and the database directory at `${DB_DIR:-${STORAGE}}:/opt/ommr4all/db`, and serves via Apache2 + mod_wsgi. The build has **two stages**: a `node:24` stage runs `ommr4all-deploy/deploy/build_client.sh` (Node 24 because `@angular/cli` 22.2.6 requires `^22.22.3 || ^24.15.0 || >=26.0.0`, which `deploy.py`'s pre-flight also checks) (the same script the bare-metal deploy calls) and the runtime stage copies only `dist/` out of it, so Node.js and node_modules stay out of the image; `deploy.py --skip-client-build` then skips the npm/ng part but still copies the bundles into the server's static directory. The runtime stage still holds *two* copies of the checkout (`ommr4all-deploy-src` from `COPY .` plus the deployed `ommr4all-deploy`); deleting the first one cannot shrink the image, since its layer keeps the files - that would need a builder/runtime split of the whole deploy. The container entrypoint (`ommr4all-deploy/docker/entrypoint.sh`) backs up the SQLite DB, runs migrations, seeds the default models, and creates the superuser before starting Apache. It normally runs as **root** (Apache then drops to `www-data`), but detects an unprivileged uid and skips every `chmod`/`chown` — that is what makes `runAsUser: 33` + `fsGroup` possible, the mode the Kubernetes deployment actually runs in. Three things in the image exist only for it, and all three were found the hard way in the cluster: `/var/run/apache2` and `/var/lock/apache2` belong to uid 33 (pid file, mutexes, mod_wsgi socket; `OMMR4ALL_APACHE_RUN_DIR` moves them when a runtime mounts a tmpfs over `/run`), Debian's `ports.conf` is **emptied** and `000-default` plus `other-vhosts-access-log` are **disabled** (port 80 is unbindable without `NET_BIND_SERVICE` → `AH00072`, and both write log files into `/var/log/apache2` that `apachectl configtest` creates as root during the build → `AH00091`), and `MPLCONFIGDIR` points into the cache volume because matplotlib would otherwise rebuild its font cache in `/tmp` on every start. Compose hides the port problem: it sets `ip_unprivileged_port_start=0`, so `docker-compose.nonroot.yml` sets that sysctl to 1024 to behave like the cluster. Root stays the *default* because compose bind mounts usually belong to root and cannot be repaired without it — `docker-compose.nonroot.yml` (`user: "33:33"` for web and ws, plus a storage directory chowned to 33) is how the unprivileged mode gets tested locally. Mount points of named volumes are created in the image as `www-data` for the same reason: a mount point the runtime creates belongs to root, and an unprivileged container can neither write nor chown it.

Storage and database locations are resolved from two env vars read by `settings.py` (`OMMR4ALL_STORAGE_ROOT`, `OMMR4ALL_DB_PATH`) and set by compose from `.env`. `run_deploy.py` only rewrites the *defaults* of those `os.environ.get(...)` calls, so bare-metal deploys keep the baked-in paths while Docker overrides them at runtime. A third path, `OMMR4ALL_DEFAULT_MODELS_ROOT`, moves the default models out of the image (see Key Architecture Notes).

**Reverse proxy / CSRF**: the container speaks plain HTTP on 8001, so when a TLS-terminating proxy sits in front of it Django's origin check compares the browser's `Origin: https://host` against its own `http://host` and rejects every POST — the visible symptom is "CSRF verification failed" on the `/admin/` login. `settings.py` therefore sets `SECURE_PROXY_SSL_HEADER` + `USE_X_FORWARDED_HOST` unless `OMMR4ALL_TRUST_PROXY_HEADERS=0`, and accepts extra origins (scheme included, comma separated) via `OMMR4ALL_CSRF_TRUSTED_ORIGINS`. Django logs the concrete rejection reason to the `django.security.csrf` logger, i.e. into `docker compose logs web` (bare metal: `/var/log/apache2/ommr4all-error.log`). Bare-metal deploys have no `.env`: `settings.py` reads `os.environ` at import time, so Apache's `SetEnv` does not reach it — both variables go into `/etc/apache2/envvars` followed by a *restart*, the same route the README documents for `REDIS_URL`.

## Key Architecture Notes

- **Django settings** are dynamically rewritten during deployment (`run_deploy.py` patches the `ALLOWED_HOSTS` fallback, `DEBUG`, `_SECRET_KEY_FALLBACK`, and the database path by string replacement, then asserts every marker — a formatting change upstream fails the deploy instead of shipping dev settings).
- **`ALLOWED_HOSTS`**: `_csv_env('OMMR4ALL_ALLOWED_HOSTS') or []`, with `run_deploy.py` rewriting the `[]` fallback to `["*"]` — correct behind a proxy, which decides what names arrive. The env var is the way to restrict it when the app is exposed directly. Both the replacement pattern and the marker assertion contain the `_csv_env(...)` call, so reformatting that line fails the deploy loudly.
- **`SECRET_KEY`**: `settings.py` reads `DJANGO_SECRET_KEY` from the environment and falls back to `_SECRET_KEY_FALLBACK`, the literal `run_deploy.py` fills with a key generated once into `/opt/ommr4all/.secret_key`. In an image that literal is new with every build, which invalidates all sessions *and* JWTs (`SIMPLE_JWT["SIGNING_KEY"]`), hence the env var — set it for `web` and `ws` alike (the compose `x-ommr4all-env` anchor). Bare metal: `/etc/apache2/envvars` + restart, like `REDIS_URL`.
- **`internal_storage` is read-only except for `default_models`.** The admin PUT (`restapi/views/administrativedefaultmodels.py`) copies a model into `<default_models>/<style>/<model_dir>`, `Model.mark_used()` writes a `usage.json` next to every model a prediction loads, and the admin model view deletes in there — all inside the checkout, i.e. inside the image, where the Apache workers (`www-data`) cannot write and a restart discards everything. `settings.DEFAULT_MODELS_ROOT` (`OMMR4ALL_DEFAULT_MODELS_ROOT`, compose: a named volume) relocates exactly that tree; `INTERNAL_STORAGE_ROOT` keeps the read-only assets (dictionaries, hyphenation, keyboards, monodi renderer) in the checkout. Everything resolves through `ModelsId.path()` / `database_internal.DEFAULT_MODELS` / `DatabaseBook.local_default_models_path()`, so stored `i/<style>/…` model ids stay valid. `manage.py seed_default_models` copies the shipped models into the target, **only where a `<style>/<model_dir>` is missing** (never overwriting a configured default), and is a no-op when the target is the shipped location; the container entrypoint runs it after `migrate`. Placeholder dirs must be seeded too — a missing `french14/<model_dir>/meta.json` makes `default_model_for_style` recurse forever.
- **Pretrained weights are downloaded at runtime** and cached on a volume: the HF hub (Swin `omr/steps/end2end/networks.py`, Chandra `omr/steps/text/llm/adapters.py`, DINO `omr/discovery/features/dino.py`) honours `HF_HOME`, torchvision (ConvNeXt, Mask R-CNN) `TORCH_HOME`, both set in the Dockerfile to `/opt/ommr4all/cache/...`. ultralytics is the exception: `YOLO("yolo11n.pt")` resolves against its *relative* `weights_dir` and downloads into the CWD (under mod_wsgi: `/`), so the YOLO trainers go through `omr/steps/pretrained.yolo_base_weights()`, which returns an absolute path under `YOLO_CONFIG_DIR` — a directory the entrypoint must create, since ultralytics silently falls back to `/tmp/Ultralytics` when it does not exist. `MPLCONFIGDIR` rides along on the same volume: matplotlib's cache defaults into the serving user's home (`/var/www/.config`), which an unprivileged container cannot write.
- **The notation preview needs a JVM.** `internal_storage/resources/monodi_svg_render` is a Scala tool (jars + the `bin/one-shot` launcher) that the page and document SVG endpoints shell out to, so the image installs `openjdk-17-jre-headless`. Without one the launcher prints "No java installations was detected" on *stdout* and exits 1. Everything goes through `database/file_formats/exporter/monodi/svg_render.py`, which names that case, has a timeout, and deliberately does **not** trust the exit code (the tool exits non-zero on recoverable complaints, so output containing an `<svg>` counts as success); the views turn a failure into `MonodiSvgRenderAPIError`.
- **Static files** are collected by `manage.py collectstatic` during deploy and served by Apache under an alias; in dev they are served by Django or the Angular dev server.
- **WebSocket support** is provided by Django Channels; routing is in `modules/ommr4all-server/ommr4all/routing.py`. In the Docker setup a separate `ws` service runs daphne (ASGI) with a Redis channel layer and Apache proxies `/ws` to it via `mod_proxy_wstunnel`; the dev server uses the in-memory channel layer. The proxy target is `${OMMR4ALL_WS_URL}` in `apache2.conf` — an *httpd process* variable, so it lives in `/etc/apache2/envvars` (the Dockerfile appends `: "${OMMR4ALL_WS_URL:=ws://ws:8002/ws}"`, which a container env of the same name overrides); undefined, Apache refuses to start. daphne itself needs the database *and* the storage: `restapi/consumers.py` authenticates the JWT, reads the book permissions and writes `book_documents.json` via `DatabaseBookDocuments.refresh()`.
- **Package manager**: The workspace uses `uv` (see `pyproject.toml` and `uv.lock`). The deploy scripts create uv-based virtualenvs targeting Python 3.12 (`deploy.py` at `/opt/ommr4all/ommr4all-deploy-venv`) and populate them with `uv sync --locked` via `UV_PROJECT_ENVIRONMENT`, which also installs the three workspace members as editable. `--locked` fails on a stale lock, so run `uv lock` and commit after touching any `pyproject.toml`. The torch build is selected by a uv extra, and all three variants are locked in `uv.lock`:

| `deploy.py` flag | `start.sh` flag | uv extra | torch |
|---|---|---|---|
| *(none)* | *(none)* or `--gpu` | — | PyPI wheel, already CUDA-enabled (`2.15.0`, pulling `nvidia-cudnn-cu13`), so it needs a CUDA 13 driver (580+). The Docker default. |
| `--gpu` | `--gpu-cuda` | `cuda` | newest cu126 build (`2.14.1+cu126`), for drivers predating CUDA 13 |
| `--gpu-legacy` | `--gpu-legacy` | `pascal` | `2.7.1+cu126`, last release with Pascal (sm_61) kernels |

The two flag columns differ because `start.sh --gpu` only adds the device reservation (`docker-compose.gpu.yml`) and leaves the image's default torch in place; the build is selected by the `GPU_MODE` build arg, which the Dockerfile maps to the `deploy.py` flag. `torch.cuda.is_available()` returning `False` on a host whose `nvidia-smi` works is the signature of a driver older than the baked-in CUDA; `torch.cuda.get_arch_list()` missing the card's compute capability is the signature of a card too old for it (both are printed by the verification line `start.sh` prints after a `--gpu*` start).

The workspace floor is `torch>=2.7.1` precisely so the Pascal pin can resolve; the `cuda` extra carries its own `>=2.11` floor so it doesn't collapse onto the Pascal version. The cu121 index is **not** usable — upstream stopped publishing it at torch 2.5.1.
- **Third-party git dependencies are pinned by commit.** `pixel-classifier-torch` (`OMMR4all/segmentation-pytorch`) and `guppyocr` (`uniwue-ai-ks/guppyocr`) carry an explicit `rev = "<full sha>"` in `modules/ommr4all-server/pyproject.toml`; `libpagexml3`, which guppyocr requires straight from git, is pinned through `override-dependencies` in the root `[tool.uv]` because `tool.uv.sources` only applies to direct dependencies. All three live in public GitHub repos, so no credentials are needed. To bump one, edit its `rev` (or the override string) and run `uv lock`; `uv lock --upgrade` will not move a pinned rev.
- **Page index** (`database/book_index.py`, `database/models/book_index.py`): the book folder stays the source of truth, the `BookIndex`/`PageIndex` rows are derived data keyed by file mtimes, written best-effort and stat-validated on read, so a stale or missing row self-heals on access (`manage.py reindex_books` rebuilds everything). A `PageIndex` row carries the page progress (locks, verified), the lazily computed statistics counts, the page comments, and `content`: the structural counts of `pcgts.json` (`database/page_content.py`). **The batch predicates of a step (`unprocessed`, `runnable`) must answer from `DatabasePage.page_content()`, never from `page.pcgts()`** -- the page selection endpoint runs them over every page of the book on every render of the workflow tab, and a full parse costs ~90 ms per page, i.e. 47 s and several GiB for the 532 pages of Moosburger_Graduale, long enough for the server to kill the request. `PageContent.from_page` defines what a count means, `from_pcgts_json` is the raw-json version the index stores, and `tests/test_page_content.py` holds the two to each other; a new fact means a new field there plus a bump of its `VERSION` (rows of an older version are recomputed on read). `prefill_pages(book)` hands out all pages of a book with progress and counts preloaded, which costs one query plus two stats per page.
- **Training dataset memory** (`omr/dataset/spill.py`, `omr/dataset/sample_store.py`): datasets are built from the ground truth on every run, so a big one is bounded by the RAM. `AlgorithmTrainer.dataset_spill()` hands all datasets of a run one `DatasetSpill` — a byte budget plus a lazily created scratch directory, closed in `train()`'s `finally`. The sample stores keep their samples in memory while they fit the budget (default: 40 % of the RAM free at the start, at least 512 MB, `OMMR4ALL_DATASET_MEMORY_BUDGET_MB`; `0` always spills) and write them into the directory (`OMMR4ALL_DATASET_CACHE_DIR`, default `TMPDIR`) once they don't — including the ones already collected. A re-check of the free RAM every 50 samples spills early when another training is competing for memory. "Free RAM" (`available_memory()`) is the smaller of what psutil reports for the machine and the headroom of this process' memory cgroup (`cgroup_headroom()`, v2 `memory.max` − `memory.current`, v1 `memory.limit_in_bytes` − `memory.usage_in_bytes`, both adding the reclaimable `inactive_file` back): in a container psutil sees the *host*, so without the cgroup the default budget can exceed the container limit and the kernel OOM-kills the training instead of letting it spill. No limit set (bare metal) means the psutil value as before. `tests/test_dataset_spill.py` drives both layouts through a fixture directory (`cgroup_headroom(root)`; `spill.CGROUP_ROOT` otherwise).
  - *Segmentation* (symbols `symbols_pc_torch`, staff lines): `to_memory_dataset()` returns `(df, spilled)`; `spilled` selects the segmentation library's `MaskDataset` (same DataFrame columns read from PNG paths) over `MemoryDataset`, and the data loaders then get `loader_workers(processes)`. Masks are label maps and go through PNG losslessly; a dtype PNG cannot hold raises rather than silently rounding.
  - *end2end*: `Sample.image_blob` is a `Blob` holding the JPEG crop either in memory or as a file, so `__getitem__` does not care which.
  - *OCR/seq2seq* (guppy, nautilus): those trainers write every sample into a temp directory for their library anyway, so they stream instead — `iter_text_line_nautilus_samples()` / `iter_guppy_symbol_line_samples()` into `write_line_samples()`, one line image in memory at a time. No budget involved.
  - `Dataset.load()` still caches (predictors index it repeatedly and read `operation.page_image`); training paths use `Dataset.iter_samples()` and pass `keep_original=False`, which drops the `original` column that otherwise pins every page image. On 60 pages of Pa_14819_gt (540 samples) that is +414 MB before, +133 MB now in memory, +31 MB spilled.
- **Submodule hashes** are validated during test runs by `tests/manage_gitlab-ci.py` — if submodules are updated, that file must be updated accordingly.
- **Multi-locale build**: The Angular client ships two variants (English default + German `production-de`); `ng build --configuration production` for English, `ng build --configuration production-de` for German.
- **End-to-end transcription** (`omr/steps/end2end/`, group `end2end`): one network reads a music block plus its lyric line and emits symbols, syllables and syllable→note assignments as one token sequence. Two architectures share trainer, predictor and codec: `end2end_swin` (Swin-Tiny, 224 px input, training op `train_end2end`) and `end2end_convnext` (ConvNeXt-Tiny truncated at stride 16 with 2D positional encoding, 320 px input via `convnext.meta.INPUT_HEIGHT` — models keep the height they were trained with — op `train_end2end_convnext`). On Pa_14819_gt with full training data ConvNeXt reaches ~94 % hSAR vs 68 % for Swin. The localisation loss weight is `trainer.LOC_LOSS_WEIGHT = 0.2`.
  - *Codec* (`omr/end2end/codec/codec.py`): one token per symbol, e.g. `(note|0|6|2)`, `(clef|c|7)`. Symbols of a registered class (`SymbolClass`) get `(clef|@<class_id>|7)` / `(other|@<class_id>|5)`; the classes come from `DatasetParams.symbol_label_sets` (set by `taskrunnertrainer.py` for the symbols *and* end2end groups) and travel in the model's `dataset_params.json`. Built-in tokens are byte-identical to the legacy generator — never change their format.
  - *Localisation*: a pointer head attends from the decoder state of each symbol token onto a stride-8 feature map; x comes from that, y from the predicted position in staff on the staff lines. The head and its soft-argmax always run in fp32 (under bf16 autocast x would be rounded to several pixels). Models without the head (`loc_head.*` missing in `model_best.pth`) still load and place symbols evenly.
  - *Location feedback* (`trainer.LOC_FEEDBACK`, on by default): the position of the latest symbol is fed back into the decoder input (GT positions with jitter in training, predicted positions at inference). It is detected from `loc_feedback.*` in the checkpoint, so older models load unchanged. Experiment log: `docs/end2end-experiments.md`.
  - *Lyrics*: all lyric lines in the row below a music block are candidates (`sample_builder.lyric_lines_for_music_block`): a chant starting mid-line splits the lyrics into two lines (two lyrics blocks from the layout step, or two lines of one block from the editor's splitter) while the music line stays whole. Each syllable goes to the line below its first note (`predictor.assign_chunks_to_lines`, never moving back left); a lyric line below two music blocks collects both. The crop still uses only the closest lyrics block, as in training.
  - *Chant/strophe starts*: lyric lines carry `Line.start_type` (`LineStartType` none/chant/strophe; JSON `startType`). The GT target puts `[NEW_CHANT]` / `[NEW_STROPHE]` before the first syllable of a chant/strophe line (`data_generator.line_start_markers`). At prediction a marked syllable that begins a line sets that line's start type; a marked syllable just before the next lyric line (`predictor.START_TOLERANCE` music-block heights) joins it; mid-line it splits the lyric line only at a DROP_CAPITAL block in the gap (`plan_line_starts`; marker-only splits were all wrong on Pa). The page is only changed in `apply_text_lines` (`store_to_page`, experimenter output books); `textLines` on the wire carry `startType`, changed `coords`, and for new lines `blockId` + `splitFrom`, which the editor's End2End branch applies as one undoable action. Models trained before `[NEW_STROPHE]` existed never emit it.
  - *Page prerequisites*: `AlgorithmPredictor.runnable(page)` (default true) lets a step skip pages without its input in batch runs (workflow, book operations; mirrored in the page-selection preview). End2end requires staff lines and a lyrics block.
  - *Schedule*: no LR decay and no early stopping before epoch `trainer.FULL_LR_EPOCHS` (25). The validation loss plateaus before the localisation locks in; decaying inside that plateau cost up to 11 points hSAR.
  - *Mixed precision*: both trainer and predictor get their dtype from `omr/steps/amp.autocast_dtype(device)`. `torch.cuda.is_bf16_supported()` without arguments also counts *emulated* bf16 and is therefore True on Turing (sm_75) and Pascal (sm_61), where autocasting to bf16 loses the tensor cores; the helper asks `is_bf16_supported(including_emulation=False)` (compute capability ≥ 8 on torch < 2.6) and falls back to fp16 below that. The trainer's existing `GradScaler` covers fp16. `OMMR4ALL_AMP_DTYPE=auto|bf16|fp16|fp32` overrides it (`fp32` = no autocast). Checkpoints are unaffected: they store fp32 weights, autocast only picks the compute dtype.
  - *Decoding*: beam search with `predictor.BEAM_SIZE = 4` (1 = greedy); each beam carries its own fed-back location. The experimenter also reports the lyrics CER (raw and orthography-normalised).
  - *Fine-tuning* from any older model: the codec is the old one plus appended new tokens, embedding/head rows are copied by token string, a new class token starts from its base class's row (`omr/steps/end2end/model_io.py`).
  - *Evaluation* (from `modules/ommr4all-server`): `PYTHONPATH=. python omr/experimenter/runner.py --type END2END_CONVNEXT --train <books> --test <books> --cross_folds 5 --single_folds 0 --ignore_gapped_symbols --early_stopping_max_keep 5 --n_epoch 100` reports detection P/R/F1, hSAR ("Sequence"), dSAR ("Sequence NC") and the localisation error in staff spaces next to the even-placement baseline (`omr/steps/end2end/experimenter.py`). With `--train` *and* `--test`, `--cross_folds` splits the train books into train/validation (5 → 80/20, fold 0); `--cross_folds 1` would leave no training data. Only pages with StaffLines, Layout, Symbols and Text locked are used (the trainer's `required_locks`).

---

## Data Structures & Coordinate System

### Coordinate System (applies everywhere — critical to get right)

All coordinates — PCGTS polygon points, staff-line paths, symbol positions, and pattern-match bounding boxes — use the same **height-normalised** system:

```
x_stored = pixel_x / imageHeight
y_stored = pixel_y / imageHeight
```

Both axes are divided by the image **height** (not width). Consequences:
- `y` is always in `[0, 1]`.
- `x` is in `[0, imageWidth/imageHeight]` (typically `[0, ~0.7]` for portrait pages).
- This matches the Angular SVG overlay which is forced square via `aspect-ratio: 1/1; height: 100%`.
- The SVG `viewBox="0 0 1 1"` with `preserveAspectRatio="none"` stretches the square, so SVG x=0.5 always means "50% of image height from left".

The client multiplies stored values by `Constants.GLOBAL_SCALING = 1000` on load and divides back on save, giving an internal space of height=1000 and width=`(imageWidth/imageHeight)*1000`. The JSON wire format always uses the raw height-normalised floats.

### PCGTS JSON Structure

Endpoint: `GET /api/book/{book}/page/{page}/content/pcgts`
Server view: `restapi/views/pageaccess.py → PagePcGtsView`
Server model: `database/file_formats/pcgts/`
Client model: `src/app/data-types/page/`

```jsonc
{
  "version": 1,
  "meta": { "creator": "", "created": "<ISO>", "lastChange": "<ISO>" },
  "page": {
    "imageFilename": "color_norm.jpg",
    "imageWidth": 850,      // actual pixel width of the reference image
    "imageHeight": 1200,    // actual pixel height — used as the normalisation divisor
    "p_id": "<uuid>",
    "blocks": [
      {
        "id": "<block-id>",
        "type": "music",    // BlockType: "music" | "lyrics" | "paragraph" | "heading" | ...
        "coords": "x1,y1 x2,y2 x3,y3 x4,y4",  // height-normalised polygon (space-sep pairs)
        "lines": [
          {
            "id": "<line-id>",
            "coords": "x1,y1 x2,y2 ...",       // height-normalised bounding polygon
            "reconstructed": false,
            "startType": "none",  // "none" | "chant" (opens a document) | "strophe" (new strophe, same document); legacy files: "documentStart": true → chant
            "staffLines": [
              {
                "id": "<sl-id>",
                "coords": "x1,y1 x2,y2 ...",   // height-normalised polyline path
                "highlighted": false,
                "space": false
              }
            ],
            "symbols": [
              {
                "id": "<sym-id>",
                "type": "note",   // "note" | "clef" | "accid" | "other" (bar lines etc., no sub type)
                "coord": "x,y",   // height-normalised single point
                "positionInStaff": 5,
                "noteType": 0,
                "graphicalConnection": 0,  // 0=Gaped, 1=Looped, 2=NeumeStart
                "oct": 3,
                "pname": 2        // NoteName enum value
                // "symbolClass": "<SymbolClass.id>"  // set for a runtime-registered class
              }
            ],
            "sentence": { "syllables": [] }
          }
        ]
      }
    ],
    "readingOrder": { ... },
    "annotations": { ... },
    "comments": { ... }
  }
}
```

To extract music-line AABBs in height-normalised coordinates (as done in `PatternPdfExportService`):

```typescript
// Parse coords string → find min/max y values
const ys = line.coords.trim().split(/\s+/).map(pt => Number(pt.split(',')[1]));
const minY = Math.min(...ys);
const maxY = Math.max(...ys);
```

### Pattern Search Result Structure

Operation: `symbols_pattern_matcher`
Endpoint: `PUT /api/book/{book}/operation/symbols_pattern_matcher`
Server predictor: `omr/steps/tools/symbol_pattern_matching/predictor.py`
Client component: `src/app/search/symbol-pattern-search/`

**Request body:**
```json
{
  "selection": { "count": "All", "pages": [], "selected_pages_range_as_regex": "" },
  "params": {
    "patterns": [[0, 1, -1], [2, 0, -2]],
    "syllable_only": false
  }
}
```

Each sub-pattern entry is `[pitch_interval, connection_type]`; `connection_type` is `null` (any), `0` (Gaped), or `1` (Looped). The simpler integer-only format (connection ignored) is also accepted.

**Result payload** (under `res.result.results[]`):
```jsonc
{
  "page_id": "001",
  "total_count": 12,
  "matches": [
    {
      "line_id": "<line-id>",   // references a PageLine in PCGTS
      "pattern": [0, 1, -1],   // the matched pitch-interval sequence
      "count": 4,
      "boxes": [
        {
          "x": 0.12,   // left edge   — height-normalised
          "y": 0.31,   // top edge    — height-normalised
          "w": 0.08,   // width       — height-normalised
          "h": 0.06    // height      — height-normalised
        }
      ]
    }
  ]
}
```

Box padding is computed from `avg_staff_line_distance()`:
- x: half the gap to the adjacent note (clamped to `[staff_space*0.4, staff_space*1.5]`)
- y: `staff_space * 2.0` above and below

### Client-side key types

| Type | File | Role |
|------|------|------|
| `PageCommunication` | `data-types/communication.ts` | Builds all page-scoped API URLs |
| `BookCommunication` | `data-types/communication.ts` | Builds all book-scoped API URLs |
| `PcGts` | `data-types/page/pcgts.ts` | Top-level PCGTS container |
| `Page` | `data-types/page/page.ts` | Page with blocks; internal height=1000 |
| `Block` | `data-types/page/block.ts` | Region; `type: BlockType` |
| `PageLine` | `data-types/page/pageLine.ts` | Music or text line; `coords: PolyLine` |
| `PatternStyleConfig` | `search/symbol-pattern-search/pattern-style-config/` | Typed config for box/label colours |
| `PatternPdfExportService` | `search/symbol-pattern-search/pattern-pdf-export.service.ts` | Canvas-based PDF export |

`PageCommunication` URL helpers used in the search/export feature:

```typescript
pageCom.image_url('color', 'highres_preproc')  // → /api/book/{b}/page/{p}/content/color_highres_preproc
pageCom.content_url('pcgts')                   // → /api/book/{b}/page/{p}/content/pcgts
```

### Image resolutions

| Content key | Max width | Notes |
|---|---|---|
| `color_original` | original | raw scan, no preprocessing |
| `color_highres_preproc` | 2500 px | used by the editor and PDF export |
| `color_lowres_preproc` | 1250 px | used for previews |
| `color_norm` | variable | normalised to 10 px per staff-line distance |
| `color_norm_x2` | variable | 20 px per staff-line distance |

Server constant: `database/database_file.py` → `high_res_max_width = 2500`, `low_res_max_width = 1250`.

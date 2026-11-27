# OMMR4all-deploy

Deployment/Setup of all OMMR4all services.

## Deployment with Docker

Requires [Docker](https://www.docker.com/) with the Compose plugin (or the
standalone `docker-compose` binary).

### Start

```shell
./start.sh            # add --gpu for NVIDIA GPU passthrough, --no-cache for a full rebuild
```

That is the whole setup. On the first run `start.sh` creates `.env` from
`.env.example`, creates the storage/database directories, builds the image and
starts the services. The app is then served at `http://localhost:8001`.

### GPU

`--gpu` passes the cards into the container (requires the NVIDIA driver and
`nvidia-container-toolkit` on the host; check with
`docker run --rm --gpus all ubuntu:24.04 nvidia-smi`). It does **not** change the
torch build: the image already ships a CUDA-enabled torch, but a CUDA 13 one,
which needs a driver from the 580 series or newer. For older drivers and older
cards the build has to be selected explicitly:

| Host | Flag | torch baked into the image |
|---|---|---|
| CUDA 13 driver (580+) | `--gpu` | default PyPI wheel (CUDA 13) |
| CUDA 12.x driver | `--gpu-cuda` | `2.14.1+cu126` |
| Pascal cards (GTX 10xx, P100, sm_61) | `--gpu-legacy` | `2.7.1+cu126`, the last release with sm_61 kernels |

The flag is a *build* option (`GPU_MODE`), so add `--no-cache` when switching an
already built image. Verify with the line `start.sh` prints at the end:

```shell
docker compose exec web /opt/ommr4all/ommr4all-deploy-venv/bin/python -c \
 "import torch; print(torch.__version__, torch.cuda.is_available(), torch.cuda.get_arch_list())"
```

`is_available()` as `False` while `nvidia-smi` works on the host means the driver
is older than the baked-in CUDA. A card whose compute capability is missing from
`get_arch_list()` needs a different flag even when `is_available()` is `True`.

One GPU worker slot is registered per detected card, each pinned to its device
via `CUDA_VISIBLE_DEVICES`, so a two-card host runs two GPU tasks at once. Set
`OMMR4ALL_GPUS` in `.env` to restrict this (`0,1` for specific devices, `none`
for CPU only); leave it empty to detect.

### Configuration

All settings live in the `.env` file next to `docker-compose.yml`. Edit it and
re-run `./start.sh` to apply. The most relevant ones:

| Variable | Default | Meaning |
|---|---|---|
| `PORT` | `8001` | Host port the app is served on |
| `STORAGE` | `./storage` | **Host** directory holding all book/page data |
| `DB_DIR` | *(= `STORAGE`)* | Host directory for the SQLite database — set it only if you want the database somewhere other than the storage directory |
| `DB_NAME` | `db.sqlite3` | Filename of the database in that directory |
| `DEFAULT_MODELS_DIR` | `ommr4all-default-models` | Volume (or host path) holding the default models per notation style — see below |
| `MODEL_CACHE_DIR` | `ommr4all-model-cache` | Volume (or host path) caching the pretrained weights downloaded on first use |
| `DJANGO_SUPERUSER_USERNAME` / `_EMAIL` / `_PASSWORD` | *(empty)* | Auto-create the first admin user on first start |
| `DJANGO_SECRET_KEY` | *(the key baked into the image)* | Set it to keep sessions and login tokens valid across image rebuilds (see below) |
| `OMMR4ALL_ALLOWED_HOSTS` | *(any host)* | Comma separated host names the app answers to; only needed when the container is reachable without a proxy in front of it |
| `GEMINI_API_KEY`, `OPENAI_API_KEY`, … | *(empty)* | Optional LLM providers for the `text_llm` step |
| `OMMR4ALL_DATASET_MEMORY_BUDGET_MB` | *(40 % of the free RAM)* | How much of a training dataset to keep in memory before writing it to disk |
| `OMMR4ALL_DATASET_CACHE_DIR` | *(container temp dir)* | Where those samples are written; mount a volume here for datasets larger than the writable layer |

Training datasets are built from the ground truth on every run and kept in
memory; once they exceed the budget they are written to disk and read back batch
by batch, so a dataset larger than the RAM no longer ends the run with a
`MemoryError`. The scratch directory is removed when the training ends.

Both directories are bind-mounted into the container, so data and database
survive rebuilds. By default the database is `<STORAGE>/db.sqlite3`, i.e. data
and database stay together and can be moved as one directory.

The **default models** per notation style — what the admin page "default models"
configures — ship inside the image, but the application writes there: setting a
default copies a model into that directory, and every prediction records its use
next to the model it loaded. They are therefore kept on their own volume
(`DEFAULT_MODELS_DIR`): on start the shipped models are copied into it, only the
ones that are missing, so a default you configured is never overwritten and
survives a rebuild. The first start copies ~281 MB. The copy is done by
`manage.py seed_default_models`, which can also be run by hand:

```shell
docker compose exec web /opt/ommr4all/ommr4all-deploy-venv/bin/python \
  /opt/ommr4all/ommr4all-deploy/modules/ommr4all-server/manage.py seed_default_models --dry-run
```

The rest of `internal_storage` (dictionaries, hyphenation, virtual keyboards, the
monodi renderer) is only ever read and stays inside the image.

Some **pretrained weights** are not shipped but downloaded on first use: Swin for
end-to-end transcription, Chandra for the local LLM transcription (several GB),
DINO for the discovery, torchvision's ConvNeXt and Mask R-CNN, and the YOLO base
checkpoints. They are cached on the `MODEL_CACHE_DIR` volume (`HF_HOME`,
`TORCH_HOME` and `YOLO_CONFIG_DIR` point there), so a rebuild does not download
them again. The container needs access to `huggingface.co` and
`download.pytorch.org` the first time each is used; deleting the volume only
costs another download.

The Django **secret key** is generated during the image build and written into
`settings.py`. It also signs the login tokens, so every rebuild logs all users
out, and anyone who can pull the image can read it. Set `DJANGO_SECRET_KEY` in
`.env` to keep one stable key outside the image — it takes precedence over the
baked-in one and is shared by `web` and `ws`, which must agree on it.

Optionally select submodule branches in `.env` and check them out with
`./setup_branches.sh` before starting.

The image is built from your **local checkout** (including the submodule
branches you have checked out). On container start the entrypoint backs up the
SQLite database, applies migrations, and — if `DJANGO_SUPERUSER_USERNAME` is
set in `.env` — creates the initial superuser automatically.

The container runs as **root** and Apache drops to `www-data` for its workers;
the entrypoint uses that to make the mounted storage and database writable for
them. It can also run as the unprivileged user 33, which is what a Kubernetes
namespace with Pod Security "restricted" requires. The ownership fixes are then
skipped with a note in the log, so whatever is mounted has to be writable for
that user beforehand. `docker-compose.nonroot.yml` sets this up for a local
test:

```shell
mkdir -p ./storage-nonroot && sudo chown -R 33:33 ./storage-nonroot
STORAGE=./storage-nonroot DB_DIR=./storage-nonroot \
  docker compose -f docker-compose.yml -f docker-compose.nonroot.yml up --build
```

A separate storage directory because the usual `./storage` belongs to root —
that is why root stays the default for the normal setup. The two named volumes
need no preparation: the image creates their mount points owned by `www-data`,
and docker copies that ownership into a fresh volume. In Kubernetes an
`fsGroup` does the same for the PVCs.

Three services are started: `web` (Apache + mod_wsgi), `ws` (daphne, serves
`/ws` websockets proxied through Apache) and `redis` (shared channel layer).
Apache's proxy target for `/ws` is `OMMR4ALL_WS_URL`, which defaults to the `ws`
service; set it only if daphne runs somewhere else.

To create a superuser manually instead:
```shell
docker compose exec web /opt/ommr4all/ommr4all-deploy-venv/bin/python \
  /opt/ommr4all/ommr4all-deploy/modules/ommr4all-server/manage.py createsuperuser
```

### Updating

```shell
git pull --recurse-submodules
./start.sh
```

Run `docker image prune -f` to clean up unused older images.

### Stopping

```shell
./start.sh --stop
```

## Deployment without Docker

Follow the steps in the `Dockerfile` — the runtime stage, that is; its first
stage only builds the Angular client so that Node.js stays out of the image
(Apache2 + mod_wsgi, venv at `/opt/ommr4all/ommr4all-deploy-venv`,
`python3 ommr4all-deploy/deploy.py`). On bare metal `deploy.py` builds the client
itself and therefore needs Node.js 22.22.3+, 24.15+ or 26+ (what the Angular
CLI accepts); `--skip-client-build` uses the bundles
already in `modules/ommr4all-client/dist` instead.
For automatic deployment a `gitlab-runner` can be registered with either tag:
* `deployment-production`: redeploy when a new version tag is added
* `deployment-master`: redeploy when `master` is updated

The runner needs `uv` and a Node.js the Angular CLI accepts (22.22.3+, 24.15+
or 26+) on `PATH` — the deploy script checks both and aborts early with that
message instead of failing later inside `ng build`. `uv` auto-fetches CPython 3.12 for the venv.

### One-time server setup

`deploy.py` builds the client, installs dependencies, migrates and swaps the code
in — but it does **not** install the Apache site. On a new machine, once:

```shell
sudo cp ommr4all-deploy/deploy/apache2.conf /etc/apache2/sites-available/ommr4all.conf
sudo a2enmod proxy proxy_http proxy_wstunnel     # required: the config uses ProxyPass
sudo a2ensite ommr4all.conf
sudo apachectl configtest && sudo systemctl reload apache2
```

`a2enmod` is not optional — `ProxyPass` is an unknown directive without `mod_proxy`
and Apache will refuse to start. If you do not need websockets, delete the two
`ProxyPass` lines from the vhost instead and skip those modules. The shipped config
points `/ws` at the Docker service host `ws`; change it to `127.0.0.1` on bare metal
(see the websocket section).

**mod_wsgi must match the venv's Python.** The deploy venv is Python 3.12, and
mod_wsgi is compiled against one specific Python minor version — `python-home=`
only redirects the venv prefix, it cannot change the interpreter inside the module.
A mod_wsgi built for another version (e.g. an old `mod_wsgi-py38.so` left over from
a previous install) fails at startup. Use the distro package, whose Python matches
the system `python3`:

```shell
sudo apt install libapache2-mod-wsgi-py3    # Ubuntu 24.04 -> Python 3.12
sudo a2enmod wsgi
apachectl -M | grep wsgi                    # verify exactly one wsgi_module
```

Remove any hand-written `LoadModule wsgi_module ...` line when using the package —
loading it twice is an error. On a distro whose `python3` is not 3.12, build the
module against the deploy venv instead (`pip install mod_wsgi` in the venv, then
`mod_wsgi-express module-config` for the `LoadModule` line) — but add `mod_wsgi` to
`modules/ommr4all-server/requirements.txt`, because `deploy.py` deletes and rebuilds
the venv on every deploy and would otherwise remove the module Apache loads.

### File permissions

Apache serves as `www-data`, while `deploy.py` runs as the deploying user (often
root), so everything it creates would otherwise be unwritable for the site. Since
2026-07-26 `run_deploy.py` chowns the storage tree and the database to the Apache
user at the end of each deploy (`--web-user` to change it, `--skip-permission-fix`
to opt out if you manage permissions via ACLs or a shared group).

If the database lives outside the storage tree — which is the default, at
`/opt/ommr4all/db.sqlite3` — its directory must also be writable so SQLite can
create its `-journal`/`-wal` files. The deploy widens just that one directory and
logs a warning; deploying with `--dbdir /opt/ommr4all/storage` keeps data and
database together and avoids it.

Books copied onto the server by hand (rsync, unzip, `manage.py` run as root) are
owned by that user again. Re-running the deploy fixes them, or do it directly:

```shell
sudo chown -R www-data: /opt/ommr4all/storage
```

### Django secret key

`deploy.py` generates the key once into `/opt/ommr4all/.secret_key` and writes it into
`settings.py`, so repeated deploys on the same machine keep it. To manage it outside the
checkout instead — a shared key for several hosts, or one that survives a reinstall — set
`DJANGO_SECRET_KEY`, which takes precedence over the baked-in value:

```shell
echo 'export DJANGO_SECRET_KEY=…' | sudo tee -a /etc/apache2/envvars
sudo systemctl restart apache2
```

Same rule as `REDIS_URL` below: the *process* environment, i.e. `/etc/apache2/envvars` and
a **restart**, not `SetEnv`. If daphne serves the websockets it needs the same value, so
put it in the systemd unit of that service as well — the key signs the login tokens both
processes verify.

`OMMR4ALL_ALLOWED_HOSTS` works the same way. The deploy sets `ALLOWED_HOSTS` to `["*"]`,
which is what a vhost in front of the app expects; set the variable to a comma separated
list of host names if the app is reachable directly.

### Large training datasets

Training datasets are built from the ground truth on every run and kept in
memory. When they exceed a budget — by default 40 % of the RAM free when the run
starts — they are written to a scratch directory instead and read back batch by
batch, which is removed again when the training ends. Both the budget and the
directory can be set via the environment:

```shell
echo 'export OMMR4ALL_DATASET_MEMORY_BUDGET_MB=8000' | sudo tee -a /etc/apache2/envvars
echo 'export OMMR4ALL_DATASET_CACHE_DIR=/var/tmp/ommr4all-datasets' | sudo tee -a /etc/apache2/envvars
sudo systemctl restart apache2
```

"RAM free" is the smaller of what the machine reports and what the process'
memory cgroup still allows, so in a container (Docker `--memory`, a Kubernetes
memory limit) the budget follows the *container* limit instead of the host's free
memory — without that the default budget could exceed the limit and the kernel
would kill the training instead of letting it spill. Without a limit nothing
changes.

As with `REDIS_URL`, `settings.py` and the trainers read `os.environ` at import
time, so this has to be the *process* environment (`/etc/apache2/envvars` plus a
**restart**, not `SetEnv`). Point `OMMR4ALL_DATASET_CACHE_DIR` at a filesystem
with room for the whole dataset; the scratch files are roughly the size the
dataset would have had in memory (less for masks, which compress well).

### Behind a TLS reverse proxy (CSRF)

The shipped vhost is **plain HTTP** on port 8001. When TLS is terminated by something
in front of it, the request reaches Django as `http://…` while the browser sends
`Origin: https://…`. Django compares the two on every unsafe request, sees a mismatch
and answers **"Forbidden (403) CSRF verification failed"**. The API is unaffected (it
authenticates with a JWT bearer token, which is CSRF-exempt), so the symptom is
usually just that the Django admin login stops working. The rejection reason is logged:

```shell
sudo grep -i csrf /var/log/apache2/ommr4all-error.log | tail
# Forbidden (Origin checking failed - https://your.host does not match any trusted origins.)
```

`settings.py` trusts `X-Forwarded-Proto`/`X-Forwarded-Host` by default
(`OMMR4ALL_TRUST_PROXY_HEADERS=0` disables it), which resolves this **if the proxy sends
those headers**. Apache's `mod_proxy` does not add `X-Forwarded-Proto` on its own — if you
own the fronting vhost, add it there:

```apache
ProxyPreserveHost On
RequestHeader set X-Forwarded-Proto "https"
```

If the proxy is not yours to configure, name the public origin instead. Like `REDIS_URL`
above this has to be in the *process* environment, i.e. `/etc/apache2/envvars`, followed by
a restart (not a reload):

```shell
echo 'export OMMR4ALL_CSRF_TRUSTED_ORIGINS=https://your.host' | sudo tee -a /etc/apache2/envvars
sudo systemctl restart apache2
```

Scheme included, no trailing slash; comma-separate several origins. `/etc/apache2/envvars`
lives outside the checkout, so the setting survives redeploys.

### Websockets on bare metal (live document/chant updates)

`deploy.py` sets up the WSGI (Apache + mod_wsgi) app but does **not** provision the
ASGI websocket stack. Without it, live-update features silently do nothing behind
mod_wsgi (the in-memory channel layer can't cross worker processes). To enable them:

1. Install and run **Redis** (`sudo apt install redis-server`), then make
   `REDIS_URL` visible to **both** processes so `settings.py` selects the Redis
   channel layer instead of the in-memory fallback.

   For Apache this means the *process* environment — `settings.py` reads
   `os.environ` at import time, so Apache's `SetEnv` does **not** work (it only
   populates the per-request WSGI environ). Put it in `/etc/apache2/envvars`,
   which `apachectl` sources before starting, then restart (not reload) Apache:

   ```shell
   echo 'export REDIS_URL=redis://localhost:6379/0' | sudo tee -a /etc/apache2/envvars
   sudo systemctl restart apache2
   ```

2. Run **daphne** (ASGI) on port 8002, e.g. a systemd unit:

   ```ini
   [Service]
   Environment=REDIS_URL=redis://localhost:6379/0
   WorkingDirectory=/opt/ommr4all/ommr4all-deploy/modules/ommr4all-server
   ExecStart=/opt/ommr4all/ommr4all-deploy-venv/bin/daphne -b 127.0.0.1 -p 8002 --proxy-headers ommr4all.routing:application
   Restart=always
   ```

3. Proxy `/ws` from Apache to daphne (needs `a2enmod proxy proxy_wstunnel`). The
   vhost in `ommr4all-deploy/deploy/apache2.conf` proxies to `${OMMR4ALL_WS_URL}`,
   an environment variable of the httpd process — so it goes into
   `/etc/apache2/envvars` as well, with the local daphne as the target:

   ```shell
   printf '%s\n' ': "${OMMR4ALL_WS_URL:=ws://127.0.0.1:8002/ws}"' 'export OMMR4ALL_WS_URL' \
     | sudo tee -a /etc/apache2/envvars
   sudo systemctl restart apache2
   ```

   Apache resolves the variable while reading the config, so it must be defined
   before it starts — an undefined one makes the two `ProxyPass` directives
   invalid and Apache refuses to start. (The image sets the default
   `ws://ws:8002/ws`, its compose service name, in the same file.)

Defer this unless live updates are needed now; the rest of the app works without it.

## Development setup

See `CLAUDE.md` for the full, up-to-date instructions. Short version
(requires Python ≥3.12, Node.js 22.22.3+/24.15+/26+, `uv`):

```shell
# Backend
uv sync                                   # from the repo root
cd modules/ommr4all-server
python manage.py migrate
python manage.py runserver

# Frontend
cd modules/ommr4all-client
npm install
npm start                                 # English; npm run start-de for German
```

## Image-diverse page assignments

In a book's **Page assignments** tab, a logged-in editor with READ_WRITE access can
request a number of suggested pages for themselves. The **From page** and **To page**
selectors default to the first and last page. Narrow them to skip covers, bindings,
or other pages not worth correcting. The inclusive range follows book page order,
not lexical page-label order; pages outside it are neither embedded nor selected.
A background DINO task embeds the remaining original page images (up to 448 px per
side), selects visually diverse, unassigned pages that are not finished, and creates
one assignment atomically. Partly annotated pages remain eligible; finished and
already-assigned pages *within the range* inform diversity but are never selected.
Missing or unreadable images are skipped; if too few eligible pages remain, no
assignment is created. This is an appearance heuristic, not a guarantee of better
fine-tuning accuracy. The task requires a configured long CPU or GPU worker and a
downloadable/cached DINO model. API callers can pass `fromPage` and `toPage` with
`count` to `PUT /api/book/{book}/assignments/self`; omitting both keeps the full book.

Book permission managers can instead choose several users and a page count **per user**
in the same tab, then start **Suggested assignments for users**. The task embeds the
range once and creates one assignment per selected user. Each user receives distinct,
unassigned, unfinished pages; if the range lacks enough eligible images for *all*
users, none of the assignments is created. The manager can leave the tab and return
to see the running task. API callers use
`PUT /api/book/{book}/assignments/suggested` with
`{"usernames":["alice","bob"],"count":5,"fromPage":"001","toPage":"099"}`;
`count` is per user. The task status is available at
`GET /api/book/{book}/assignments/suggested/task/{task_id}` to its creator.

For offline suggestions without a task or assignment, run from the server module:

```shell
uv run python -m omr.discovery.cli suggest-pages --book demo \
  --page-method whole_image --count 10
```

The default `--page-method staff_foreground` retains staff-crop/PCGTS-based
suggestions for symbol fine-tuning. Whole-image mode works for books with
original images and no annotated music lines. Both modes exclude Symbols-locked
pages by default offline; use `--corrected-pages` to override the reference set.

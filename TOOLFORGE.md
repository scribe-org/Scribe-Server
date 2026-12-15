<a id="top"></a>

# [Toolforge Deployment](https://toolsadmin.wikimedia.org/)

[Toolforge](https://wikitech.wikimedia.org/wiki/Help:Toolforge) is Wikimedia's hosting platform for community tools. This guide walks you through deploying Scribe-Server on Toolforge from scratch — no prior Toolforge experience needed. To deploy Scribe Server here, you first apply at [toolsadmin.wikimedia.org](https://toolsadmin.wikimedia.org/) with the relevant project details. After your application is approved, you gain SSH access and can set up the environment, database, and web service described below.

## Contents

- [Practical Workflow](#practical-workflow)
  - [SSH into Toolforge](#ssh-into-toolforge)
  - [Set Up Go](#set-up-go)
  - [Configure Database](#configure-database)
  - [Create Start Script](#create-start-script)
  - [Build and Run the Server](#build-and-run-the-server)
    - [Building Locally](#building-locally)
    - [Deploying with GitHub Actions](#deploying-with-github-actions)
  - [Data Update Checks](#data-update-checks)
  - [Python Tooling Setup](#python-tooling-setup)
  - [Install PyICU](#install-pyicu)

## Practical Workflow

### SSH into Toolforge

Connect to the login node using your Wikimedia developer account:

```bash
ssh {user_id}@login.toolforge.org
```

Once inside, switch to the Scribe tool account so all subsequent commands run in the correct project context:

```bash
become testserver-scribe
```

> [!NOTE]
> The production tool is `scribe-server`. Replace `testserver-scribe` in this guide with the name of the tool you're deploying to.

Then clone the repository into your project directory:

```bash
git clone https://github.com/scribe-org/Scribe-Server.git
cd Scribe-Server
```

<sub><a href="#top">Back to top.</a></sub>

### Set Up Go

Toolforge's [pre-built web images](https://wikitech.wikimedia.org/wiki/Help:Toolforge/Web#Other_/_generic_web_servers) do not include Go, so you install it manually into your home directory.

> **Note:** `go-sqlite3` requires CGo and `make`, neither of which is available on Toolforge. Use a pure-Go SQLite driver instead.

```bash
# Download Go
wget https://go.dev/dl/go1.23.6.linux-amd64.tar.gz

# Extract the tarball
tar -xzf go1.23.6.linux-amd64.tar.gz -C ~/

# Rename the directory for organization
mv ~/go ~/go1.23

# Persist environment variables across sessions
echo 'export GOROOT=$HOME/go1.23' >> ~/.bashrc
echo 'export PATH=$PATH:$GOROOT/bin' >> ~/.bashrc

# Apply changes to the current shell
source ~/.bashrc

# Verify the installation
go version

# Clean up the downloaded archive
rm go1.23.6.linux-amd64.tar.gz
```

Why this layout:

- Go is extracted to `~/go1.23` rather than `~/go` to make the version explicit and avoid conflicts if you later upgrade.
- `GOROOT` must point at your custom location because the system has no Go in `PATH`.
- Running `go run .` inside Toolforge binds to `0.0.0.0:8000` — this is expected behavior within the Toolforge network.

<sub><a href="#top">Back to top.</a></sub>

### Configure Database

Toolforge provides a shared MariaDB cluster. Your credentials are pre-written to `~/replica.my.cnf` during tool creation.

First, read your credentials:

```bash
cat ~/replica.my.cnf
```

Then copy the example config and fill in the values:

```bash
mv config-example.yaml config.yaml
nano config.yaml
```

```yaml
# Server configuration
hostPort: 8000
fileSystem: "./packs"

# Database configuration
database:
  user: {user}
  password: {password}
  host: tools-db.tools.eqiad1.wikimedia.cloud
  port: "3306"
  name: {user}__scribe_server_p
```

Replace `{user}` and `{password}` with the values from `replica.my.cnf`. The database name follows the Toolforge convention: `{user}__<db_name>`.

To inspect the database directly at any time:

```bash
mysql --defaults-file=~/replica.my.cnf \
  -h tools-db.tools.eqiad1.wikimedia.cloud \
  {user}__scribe_server_p
```

Example:

```bash
mysql --defaults-file=~/replica.my.cnf \
  -h tools-db.tools.eqiad1.wikimedia.cloud \
  s123456__scribe_server_p
```

<sub><a href="#top">Back to top.</a></sub>

### Create Start Script

> [!NOTE]
> The following only needs to be ran once.

```bash
cat > ~/Scribe-Server/start-script.sh << 'EOF'
#!/bin/bash
cd /data/project/testserver-scribe/Scribe-Server
export PORT=8000
./Scribe-Server
EOF
```

Make the script executable:

```.bash
chmod +x ~/Scribe-Server/start-script.sh
```

<sub><a href="#top">Back to top.</a></sub>

### Build and Run the Server

> [!TIP]
> The production server can be deployed from GitHub without these steps. See [Deploying with GitHub Actions](#deploying-with-github-actions).

Each time you deploy an update, stop the running service, pull the latest code, rebuild the binary, and restart:

```bash
chmod +x start-script.sh
toolforge webservice stop
git pull origin main
CGO_ENABLED=0 go build -o Scribe-Server .
toolforge webservice --mem 4Gi --cpu 2 trixie start \
  /data/project/testserver-scribe/Scribe-Server/start-script.sh

kubectl --namespace=tool-scribe-server get ingress  # check for URL
kubectl logs -l toolforge=tool --tail=50 # see logs; last 50
```

Why this sequence:

- `toolforge webservice stop` ensures the old binary is not locked when you overwrite it.
- `CGO_ENABLED=0 go build -o Scribe-Server .` produces a statically-linked binary that doesn't depend on the system libraries of the webservice image.
- `trixie` is the plain Debian image. Scribe-Server is a Go binary, so it doesn't need a language runtime image such as the deprecated `jdk17`.
- The `--mem 4Gi --cpu 2` flags allocate enough headroom for data loading on startup.

#### Building Locally

Building on Toolforge can be slow as Go's build cache and modules are stored on network storage. You can instead build the Linux binary on your own machine and upload it:

```bash
# On your machine from an up to date main branch.
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o Scribe-Server.linux .
scp Scribe-Server.linux {user_id}@login.toolforge.org:/data/project/testserver-scribe/Scribe-Server.new
```

Then on Toolforge:

```bash
become testserver-scribe
cd ~/Scribe-Server
git pull origin main
cp Scribe-Server Scribe-Server.old  # backup to roll back to
cp ../Scribe-Server.new Scribe-Server.tmp && mv Scribe-Server.tmp Scribe-Server && rm ../Scribe-Server.new
toolforge webservice stop
toolforge webservice --mem 4Gi --cpu 2 trixie start \
  /data/project/testserver-scribe/Scribe-Server/start-script.sh
```

- The uploaded file is owned by your user, so it's copied as the tool user to make the tool its owner.
- Build from the same commit that's checked out on Toolforge so that the binary matches the `static` files that are served.

#### Deploying with GitHub Actions

Maintainers can deploy the latest `main` to the production `scribe-server` tool from the [Deploy Scribe-Server to Toolforge](https://github.com/scribe-org/Scribe-Server/actions/workflows/deploy_server.yml) workflow by selecting **Run workflow** on the `main` branch. The workflow:

1. Runs the tests and builds the Linux binary.
2. Uploads the binary and updates the code on Toolforge with `git pull --ff-only` so that the `static` files match it.
3. Keeps the current binary as `Scribe-Server.old`, swaps in the new one and restarts the webservice.
4. Checks that the server is up, and restores `Scribe-Server.old` if it isn't.
5. Sends a Matrix message saying whether the deploy worked.

Notes:

- Files on Toolforge that aren't tracked by Git (e.g. `config.yaml`, `start-script.sh`, the binaries and the data in `packs`) are never changed by a deploy.
- If an update would overwrite one of these files, or a file that was edited on Toolforge, the deploy stops before changing the server, as those files can have settings that only exist on Toolforge, like the database password in `config.yaml`. The current server keeps running, and the file can then be checked by hand.
- Deploys and [data updates](./.github/workflows/update_scribe_data.yml) never run at the same time. A deploy waits for a running data update to finish.
- `Scribe-Server.old` is kept after a successful deploy so that the previous version can be restored if a problem shows up later:

  ```bash
  become scribe-server
  cd ~/Scribe-Server
  cp Scribe-Server.old Scribe-Server.tmp && mv Scribe-Server.tmp Scribe-Server
  toolforge webservice stop
  toolforge webservice --mem 4Gi --cpu 2 trixie start \
    /data/project/scribe-server/Scribe-Server/start-script.sh
  ```

<sub><a href="#top">Back to top.</a></sub>

### Data Update Checks

The [data update workflow](https://github.com/scribe-org/Scribe-Server/actions/workflows/update_scribe_data.yml) runs on the 1st of each month. Before [`update_data.sh`](./update_data.sh) converts the new data to SQLite, it checks the data with [`check_data.sh`](./check_data.sh) so that missing data or a large drop in data isn't deployed:

1. `scribe-data cc` checks that the data has all the forms that the [data contracts](https://github.com/scribe-org/Scribe-Data/tree/main/src/scribe_data/resources/data_contracts) need.
2. `scribe-data glf` saves the total data for each language and data type to a log file, and `scribe-data clf` compares it with the log file of the previous update. The check fails if a data type has less than 80% of its previous total.
   - Drops in the totals of single fields (e.g. the plurals of English nouns) are also listed, but don't stop the update, as fields with little data can change a lot between updates.

If a check fails, the update stops before anything is deployed, so the data on Toolforge doesn't change. A Matrix message then says which check failed and what data is missing or dropped.

Missing contract forms always stop the update, as they need to be fixed in the Scribe-Data contracts.

If a drop in data is expected, like when data was removed from Wikidata on purpose, maintainers can continue the update:

1. Go to the [Update Scribe Data and Deploy to Toolforge](https://github.com/scribe-org/Scribe-Server/actions/workflows/update_scribe_data.yml) workflow.
2. Select **Run workflow** on the `main` branch, select **allow data drop** and run it.

The **allow data drop** checkbox only lets the update continue if the data drop check fails. The checks still run and their results are sent to Matrix, but the update continues. Scheduled runs can't select it, so they always stop if a check fails.

Start a new run with **Run workflow** rather than using **Re-run jobs** on the stopped run, as a re-run keeps the inputs of the original run, so the checkbox would still be unselected.

Notes:

- The log files of each deployed update are kept as a workflow artifact for 90 days, and the next update is compared with them. A forced update's totals become the new baseline, so the next update won't stop for the same drop in data.
- A form that's missing for good will stop each update until it's removed from the Scribe-Data contracts.
- If there's no log file from a previous update, like for the first update or if the last one was more than 90 days ago, only the contracts check is run.
- When running `update_data.sh` locally, the log files are saved to `data_logs/latest`. To compare the next run with them, move them to `data_logs/previous`. The threshold can be changed with `DATA_DROP_FAIL_UNDER=90 ./update_data.sh`, and `ALLOW_DATA_DROP=true ./update_data.sh` continues the update if the data drop check fails.

<sub><a href="#top">Back to top.</a></sub>

### Python Tooling Setup

> [!NOTE]
> The following is needed to Run [Scribe-Data Fetch Script](./update_data.sh) Successfully.

If you need Python tooling in the project, open a Python 3.13 shell and bootstrap pip:

```bash
toolforge webservice --mem 4Gi python3.13 shell

python3 -m venv .venv

source venv/bin/activate

curl -sS https://bootstrap.pypa.io/get-pip.py | python
```

Then run the following in the root of the project:

```bash
./update_data.sh true # we pass `true` to skip DB migration
```

Once done, exit the python shell by running: `exit`

Then run the migration:

```bash
go build -o ./bin/migrate-scribe-data ./cmd/migrate # to build migration file
./bin/migrate  # to run the migration
```

<sub><a href="#top">Back to top.</a></sub>

### Install PyICU

> [!NOTE]
> The following should be done if ICU Detection Fails.

The standard PyICU build uses `pkg-config` or `icu-config` to locate ICU headers and libraries. Neither tool is installed on Toolforge, so you must set the paths manually before running `pip install`:

```bash
export ICU_VERSION=76
export PYICU_LFLAGS="-L/usr/lib/x86_64-linux-gnu -licui18n -licuuc -licudata"
export PYICU_CFLAGS="-I/usr/include"
pip install PyICU
```

Why these variables:

- `ICU_VERSION` tells the build script which header subdirectory to target.
- `PYICU_LFLAGS` points the linker at the system ICU shared objects already present on Toolforge nodes.
- `PYICU_CFLAGS` points the compiler at the system ICU headers.

<sub><a href="#top">Back to top.</a></sub>

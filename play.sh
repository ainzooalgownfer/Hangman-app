#!/usr/bin/env bash
# Starts the server if it isn't running, then the client.
#
#   ./play.sh        graphical client (tkinter)
#   ./play.sh cli    terminal client
#   ./play.sh certs  only create the TLS certificate (certs/), if it's missing
#
# The server logs are shown in this terminal too.
#
# The server runs with Docker, or is built with Go if Docker isn't running.
# It is stopped when the client closes, unless it was already running before.

set -euo pipefail
cd "$(dirname "$0")"

MODE=${1:-gui}
HOST=127.0.0.1
PORT=5050
RUN_DIR=.run
started=""
SINCE=$(date -u +%Y-%m-%dT%H:%M:%SZ) # only show logs from this run

# local_ips prints this machine's IPv4 addresses (not 127.x): the ones players
# on other computers type to reach the server. Works on Linux, WSL and macOS.
local_ips() {
	if command -v ip >/dev/null; then
		ip -4 -o addr show scope global | awk '$2 != "lo" {print $4}' | cut -d/ -f1
	else
		ifconfig | awk '/inet / && $2 !~ /^127\./ {print $2}'
	fi
}

# make_ca creates, once, a small certificate authority: certs/ca.crt (public,
# given to the players once) and certs/ca.key (secret, never leaves this machine).
# Clients trust the authority, so a new server certificate signed by it is
# accepted without sending anything again.
make_ca() {
	[ -f certs/ca.crt ] && [ -f certs/ca.key ] && return
	echo "Creating the certificate authority in certs/ (once)..."
	mkdir -p certs
	openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
		-keyout certs/ca.key -out certs/ca.crt -subj "/CN=Hangman local CA" \
		-addext "basicConstraints=critical,CA:TRUE" \
		-addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
	chmod 600 certs/ca.key
	rm -f certs/server.crt # signed by an older authority, or self-signed: make it again
	echo "Give certs/ca.crt to the players on other computers, once, as server.crt"
	echo "next to their client. Never send ca.key or server.key."
}

# make_certs makes sure certs/server.crt is signed by the authority and valid
# for every name a client may use: localhost, 127.0.0.1, ::1, "server" (the
# client container), and this machine's current network addresses. It is made
# again when one of those addresses isn't in it (another Wi-Fi, a phone hotspot).
# The client checks the server against client/server.crt, which holds ca.crt.
make_certs() {
	local ips san missing="" ip
	make_ca
	ips=$(local_ips)
	san="DNS:localhost,DNS:server,IP:127.0.0.1,IP:::1"
	for ip in $ips; do
		san="$san,IP:$ip"
	done

	if [ -f certs/server.crt ] && [ -f certs/server.key ] &&
		openssl verify -CAfile certs/ca.crt certs/server.crt >/dev/null 2>&1; then
		for ip in $ips; do
			openssl x509 -in certs/server.crt -noout -ext subjectAltName 2>/dev/null |
				grep -q "IP Address:$ip\(,\|$\)" || missing="$missing $ip"
		done
		[ -z "$missing" ] && { cp certs/ca.crt client/server.crt; return; }
		echo "The server certificate doesn't cover$missing: signing a new one."
	else
		echo "Signing the server certificate..."
	fi

	openssl req -new -newkey rsa:2048 -nodes \
		-keyout certs/server.key -out certs/server.csr -subj "/CN=localhost" 2>/dev/null
	openssl x509 -req -in certs/server.csr -CA certs/ca.crt -CAkey certs/ca.key \
		-CAcreateserial -days 365 -out certs/server.crt 2>/dev/null -extfile <(printf '%s\n' \
		"subjectAltName=$san" \
		"basicConstraints=CA:FALSE" \
		"keyUsage=digitalSignature,keyEncipherment" \
		"extendedKeyUsage=serverAuth" \
		"subjectKeyIdentifier=hash" \
		"authorityKeyIdentifier=keyid,issuer")
	rm -f certs/server.csr
	# The server container runs as user 65534, which must be able to read the key.
	chmod 644 certs/server.key
	cp certs/ca.crt client/server.crt
	echo "Players on other computers connect to $(echo $ips | sed 's/ / or /g'), port $PORT."
	echo "They keep the ca.crt they already have. Restart the server if it was running:"
	echo "docker compose restart server"
}

port_open() {
	(exec 3<>"/dev/tcp/$HOST/$PORT") 2>/dev/null
}

start_server() {
	if docker info >/dev/null 2>&1; then
		echo "Starting the server with Docker..."
		docker compose --progress quiet up -d --build server
		started=docker
	elif command -v go >/dev/null; then
		echo "Docker isn't running: building the server with Go..."
		mkdir -p "$RUN_DIR"
		(cd server && go build -o "../$RUN_DIR/hangman" ./cmd/server)
		cp server-config/config.yaml server/words.json "$RUN_DIR/"
		cp -r certs "$RUN_DIR/"
		(cd "$RUN_DIR" && exec ./hangman >server.log 2>&1) &
		started=$!
	else
		echo "Neither Docker nor Go is available. Start Docker Desktop and try again." >&2
		exit 1
	fi

	for _ in $(seq 30); do
		port_open && return
		sleep 0.5
	done
	echo "The server didn't start on port $PORT." >&2
	exit 1
}

stop_server() {
	case "$started" in
	"") ;;
	docker) docker compose --progress quiet stop server ;;
	*) kill "$started" 2>/dev/null || true ;;
	esac
	if [ -n "$started" ]; then echo "Server stopped."; fi
}

# logs_cmd prints the command that follows the server's logs from this run.
logs_cmd() {
	if docker compose ps -q server 2>/dev/null | grep -q .; then
		echo "docker compose logs -f --no-log-prefix --since $SINCE server"
	elif [ -f "$RUN_DIR/server.log" ]; then
		echo "tail -n +1 -f $RUN_DIR/server.log"
	fi
}

# follow_logs streams the server's logs in the background (sets $logs_pid).
follow_logs() {
	local cmd
	cmd=$(logs_cmd)
	[ -n "$cmd" ] || return 0
	$cmd &
	logs_pid=$!
}

cleanup() {
	if [ -n "$logs_pid" ]; then kill "$logs_pid" 2>/dev/null || true; fi
	stop_server
}
logs_pid=""
trap cleanup EXIT

if [ ! -f server/go.mod ] || [ ! -f client/client.py ]; then
	echo "Fetching the submodules..."
	git submodule update --init
fi

make_certs
if [ "$MODE" = certs ]; then
	exit 0
fi

if port_open; then
	echo "Server already running on port $PORT."
else
	start_server
	echo "Server ready on port $PORT."
fi

case "$MODE" in
gui)
	if ! python3 -c 'import tkinter' 2>/dev/null; then
		echo "tkinter is missing. Debian/Ubuntu: sudo apt install python3-tk  ·  Mac: brew install python-tk" >&2
		exit 1
	fi
	echo "Opening the game. Keep \"Connexion chiffrée (TLS)\" checked."
	echo "Server logs:"
	follow_logs
	python3 client/gui.py
	;;
cli)
	echo "Server logs:"
	follow_logs
	python3 client/client.py "$HOST" "$PORT" --tls
	;;
*)
	echo "Usage: ./play.sh [gui|cli|certs]" >&2
	exit 1
	;;
esac

default:
    @just --list

# Compose service to operate on, without the vpn- prefix
instance := "lith"

build:
    docker build -t amn-vpn:latest .

up:
    docker compose up -d --build

down:
    docker compose down

logs instance=instance:
    docker compose logs -f vpn-{{instance}}

status instance=instance:
    docker compose exec vpn-{{instance}} awg show

shell instance=instance:
    docker compose exec vpn-{{instance}} sh

test:
    ./test/run-test.sh

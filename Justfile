default:
    @just --list

build:
    docker build -t amn-vpn:latest .

up:
    docker compose up -d --build

down:
    docker compose down

logs:
    docker compose logs -f vpn

status:
    docker compose exec vpn awg show

shell:
    docker compose exec vpn sh

test:
    ./test/run-test.sh

# syntax=docker/dockerfile:1
#
# 멀티 스테이지 이미지: 이미지 안에서 프런트엔드(Next 정적 빌드)와 Go 단일 바이너리를 직접 컴파일한다.
#   web     : web/ 을 npm ci + npm run build:static 으로 빌드해 web/out 을 만든다.
#   gobuild : web/out 을 server/webui/dist 로 가져와 -tags embedui 로 순수 Go(CGO_ENABLED=0) 바이너리를 컴파일한다.
#   runtime : 상용 도구만 설치하고 gobuild 의 바이너리와 start.sh, skills/ 를 넣는다.
# 외부 CI 산출물(dist/)에 의존하지 않으므로 저장소만 클론해도 그대로 빌드된다.
#
# 로컬 빌드:
#   docker build -t artex:local .

# ---- 1) 프런트엔드 정적 빌드 ----
FROM node:22-bookworm-slim AS web
WORKDIR /src/web
COPY web/package.json web/package-lock.json ./
RUN npm ci
COPY web/ ./
RUN npm run build:static

# ---- 2) Go 바이너리 컴파일(프런트엔드 임베드) ----
FROM golang:1.26-bookworm AS gobuild
ARG TARGETARCH
# 바이너리에 박을 버전(build.sh 의 ARTEX_BUILD_VERSION 과 동일한 의미). 지정하지 않으면 dev.
ARG ARTEX_BUILD_VERSION=dev
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
# 저장소 복사 이후에 가져와야 덮어쓰이지 않는다.
COPY --from=web /src/web/out ./server/webui/dist
# build.sh 와 같은 플래그(-trimpath, -s -w, -buildid=, -X main.version). modernc.org/sqlite 는 순수 Go 라 CGO 가 필요 없다.
RUN CGO_ENABLED=0 GOOS=linux GOARCH=${TARGETARCH} go build \
      -tags embedui \
      -trimpath \
      -ldflags "-s -w -buildid= -X main.version=${ARTEX_BUILD_VERSION#v}" \
      -o /out/artex ./cmd/artex

# ---- 3) 런타임 ----
FROM python:3.12-slim-bookworm
ARG TARGETARCH
# 상용 도구: ripgrep / curl / vim 에 더해 recon 에 자주 쓰는 도구 묶음(필요에 따라 추가·삭제).
# Node 는 NodeSource 에서 20.x 를 설치한다: bookworm 기본 apt nodejs 는 18 이고, Playwright 는 >=20 을 요구한다.
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates ripgrep curl wget vim git jq unzip \
      dnsutils iputils-ping netcat-openbsd inetutils-telnet whois nmap \
    && curl -fsSL https://deb.nodesource.com/setup_20.x | bash - \
    && apt-get install -y --no-install-recommends nodejs \
    && rm -rf /var/lib/apt/lists/*
# Playwright MCP 와 CLI 를 전역으로 미리 설치한다(런타임에 npx 로 네트워크 다운로드하지 않도록).
# @playwright/mcp: browser MCP 는 `npx @playwright/mcp` 로 바로 실행한다(전역 설치 완료, -y/@latest 불필요).
# @playwright/cli: playwright-cli 를 제공하며, 설치 후 --help 로 실행 가능 여부를 확인한다.
# 다음으로 playwright(브라우저 관리 제공)를 설치하고, --with-deps 로 chromium 과 그 시스템 의존성을 미리 깔아 둔다.
# 이렇게 하면 컨테이너 안의 MCP/CLI 가 최초 기동 시 바로 쓸 수 있고, 브라우저를 네트워크로 내려받지 않는다.
RUN npm install -g @playwright/mcp@latest @playwright/cli@latest playwright@latest \
    && playwright-cli --help \
    && playwright install --with-deps chromium \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
# 바이너리는 위의 gobuild 스테이지에서 컴파일한 결과를 가져온다.
COPY --from=gobuild /out/artex /app/artex
# 감시 기동 스크립트: 프로세스 종료 후 종료 코드에 따라 다시 띄울지 결정하며, 화면의 원클릭 업데이트가 이 스크립트로 교체를 완료한다.
# 이 스크립트는 동시에 SIGTERM 을 artex 로 전달하는 일도 맡는다: docker stop 은 신호를 PID 1 에만 보내므로,
# 전달하지 않으면 artex 가 신호를 받지 못해 우아한 종료를 못 하고 10 초 뒤 SIGKILL 로 강제 종료된다.
COPY start.sh /app/start.sh
RUN chmod +x /app/artex /app/start.sh
COPY skills/ /app/skills/
# data/(SQLite + jwt.key) 영속화 지점
EXPOSE 8787 8788
ENTRYPOINT ["/app/start.sh"]
CMD ["-addr", ":8787", "-proxy", ":8788"]

#!/bin/bash
set -e

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
ARCH_ROOT_DIR=$(dirname "$SCRIPT_DIR")
# Allow running either from docs/arch/structurizr.sh or from an older scripts location.
if [[ -d "$SCRIPT_DIR/structurizr" && -d "$SCRIPT_DIR/arch-docs" ]]; then
    ARCH_ROOT_DIR="$SCRIPT_DIR"
fi

STRUCTURIZR_DIR="$ARCH_ROOT_DIR/structurizr"
ARCH_DOCS_DIR="$ARCH_ROOT_DIR/arch-docs"
IMAGES_DIR="$ARCH_DOCS_DIR/images/structurizr"
DEFAULT_PDF_OUTPUT_DIR="$ARCH_DOCS_DIR/output"
HOST_PORT_DEFAULT="8081"
HOST_PORT="$HOST_PORT_DEFAULT"
GATEWAY_PORT_DEFAULT="8080"
GATEWAY_PORT="$GATEWAY_PORT_DEFAULT"
COMPOSE_WORKSPACES_DIR=""
PDF_OUTPUT_DIR="$DEFAULT_PDF_OUTPUT_DIR"
TOOLBOX_IMAGE_DEFAULT="${STRUCTURIZR_TOOLBOX_IMAGE:-roboticvision/structurizr-toolbox:ubuntu24.04-v2}"

build_toolbox_image() {
    local image="$1"

    if docker image inspect "$image" >/dev/null 2>&1; then
        return
    fi

    echo "Building toolbox image $image"
    docker build -t "$image" - <<'DOCKERFILE'
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        bash \
        ca-certificates \
        fonts-dejavu-core \
        fonts-liberation \
        fonts-noto-core \
        fonts-noto-cjk \
        coreutils \
        docker.io \
        docker-compose-v2 \
        findutils \
        gawk \
        git \
        grep \
        pandoc \
        perl \
        sed \
        texlive-fonts-recommended \
        texlive-lang-cyrillic \
        texlive-xetex \
        lmodern \
        librsvg2-bin \
    && rm -rf /var/lib/apt/lists/*
DOCKERFILE
}

run_in_toolbox_container() {
    if [[ "${STRUCTURIZR_CONTAINERIZED:-0}" == "1" || "${STRUCTURIZR_DISABLE_TOOLBOX:-0}" == "1" ]]; then
        return
    fi

    local cmd="${1:-sync-docs}"
    case "$cmd" in
        help|-h|--help)
            return
            ;;
    esac

    if ! command -v docker >/dev/null 2>&1; then
        echo "Docker is required to run $0 in toolbox mode."
        exit 1
    fi

    local repo_root
    repo_root=$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || pwd)

    local host_pwd
    host_pwd=$(pwd)

    local host_script
    host_script=$(readlink -f "$0")

    local -a docker_sock_args
    docker_sock_args=()
    if [[ -S /var/run/docker.sock ]]; then
        local docker_sock_gid
        docker_sock_gid=$(stat -c '%g' /var/run/docker.sock)
        docker_sock_args+=(--group-add "$docker_sock_gid")
        docker_sock_args+=(-v /var/run/docker.sock:/var/run/docker.sock)
    fi

    build_toolbox_image "$TOOLBOX_IMAGE_DEFAULT"

    echo "Running in toolbox container $TOOLBOX_IMAGE_DEFAULT"
    docker run --rm \
        "${docker_sock_args[@]}" \
        --user "$(id -u):$(id -g)" \
        -e STRUCTURIZR_CONTAINERIZED=1 \
        -e STRUCTURIZR_DISABLE_TOOLBOX=1 \
        -e STRUCTURIZR_TOOLBOX_IMAGE="$TOOLBOX_IMAGE_DEFAULT" \
        -e CI="${CI:-}" \
        -e DOCKER_HOST="${DOCKER_HOST:-}" \
        -e DOCKER_TLS_CERTDIR="${DOCKER_TLS_CERTDIR:-}" \
        -v /tmp:/tmp \
        -v "$repo_root:$repo_root" \
        -w "$host_pwd" \
        "$TOOLBOX_IMAGE_DEFAULT" \
        "$host_script" "$@"
    exit $?
}

run_in_toolbox_container "$@"

create_compose_file() {
    COMPOSE_FILE="$(mktemp -t structurizr-compose-XXXXXX.yml)"
    NGINX_CONF_FILE="$(mktemp -t structurizr-nginx-XXXXXX.conf)"
    trap 'rm -f "$COMPOSE_FILE" "$NGINX_CONF_FILE" "$EXPORT_SCRIPT_FILE"' EXIT
    EXPORT_SCRIPT_FILE="$STRUCTURIZR_DIR/.export-diagrams.generated.js"
    cat > "$EXPORT_SCRIPT_FILE" <<'JS'
    const puppeteer = require('puppeteer');
    const fs = require('fs');

    const PNG_FORMAT = 'png';
    const SVG_FORMAT = 'svg';
    const IMAGE_VIEW_TYPE = 'Image';

    const IGNORE_HTTPS_ERRORS = true;
    const HEADLESS = true;
    const INITIAL_RENDER_TIMEOUT_MS = Number(process.env.STRUCTURIZR_EXPORT_RENDER_TIMEOUT_MS || '180000');
    const VIEW_RENDER_TIMEOUT_MS = Number(process.env.STRUCTURIZR_EXPORT_VIEW_TIMEOUT_MS || '120000');
    const NAVIGATION_TIMEOUT_MS = Number(process.env.STRUCTURIZR_EXPORT_NAVIGATION_TIMEOUT_MS || '60000');

    async function waitForDiagramRendered(page, timeoutMs) {
      await page.waitForFunction('structurizr.scripting && structurizr.scripting.isDiagramRendered() === true', {
        timeout: timeoutMs,
      });
      await new Promise((resolve) => setTimeout(resolve, 300));
    }

    async function changeViewAndWait(page, viewKey, timeoutMs) {
      await page.evaluate((key) => {
        structurizr.scripting.changeView(key);
      }, viewKey);
      await waitForDiagramRendered(page, timeoutMs);
    }

    if (process.argv.length < 4) {
      console.log('Usage: <structurizrUrl> <png|svg> [username] [password]');
      process.exit(1);
    }

    const url = process.argv[2];
    const format = process.argv[3];

    if (format !== PNG_FORMAT && format !== SVG_FORMAT) {
      console.log("The output format must be 'png' or 'svg'.");
      process.exit(1);
    }

    let username;
    let password;

    if (process.argv.length > 4) {
      username = process.argv[4];
      password = process.argv[5];
    }

    (async () => {
      const browser = await puppeteer.launch({
        ignoreHTTPSErrors: IGNORE_HTTPS_ERRORS,
        headless: HEADLESS,
        args: ['--no-sandbox', '--disable-setuid-sandbox'],
      });

      const page = await browser.newPage();
      page.setDefaultNavigationTimeout(NAVIGATION_TIMEOUT_MS);
      page.setDefaultTimeout(NAVIGATION_TIMEOUT_MS);

      if (username !== undefined && password !== undefined) {
        const parts = url.split('://');
        const signinUrl = parts[0] + '://' + parts[1].substring(0, parts[1].indexOf('/')) + '/dashboard';
        console.log(' - Signing in via ' + signinUrl);

        await page.goto(signinUrl, { waitUntil: 'networkidle2' });
        await page.type('#username', username);
        await page.type('#password', password);
        await page.keyboard.press('Enter');
        await page.waitForSelector('div#dashboard');
      }

      console.log(' - Opening ' + url);
      try {
        await page.goto(url, { waitUntil: 'domcontentloaded', timeout: NAVIGATION_TIMEOUT_MS });
      } catch (err) {
        console.error(' - Failed to open workspace URL within timeout:', NAVIGATION_TIMEOUT_MS, 'ms');
        console.error(' - Current URL:', page.url());
        throw err;
      }

      try {
        await page.waitForFunction(
          'typeof structurizr !== "undefined" && structurizr.scripting && structurizr.workspace',
          { timeout: INITIAL_RENDER_TIMEOUT_MS }
        );
      } catch (err) {
        const htmlSample = await page.content();
        console.error(' - Structurizr scripting API is unavailable after', INITIAL_RENDER_TIMEOUT_MS, 'ms');
        console.error(' - Current URL:', page.url());
        console.error(' - HTML sample:', htmlSample.slice(0, 500));
        throw err;
      }
      await waitForDiagramRendered(page, INITIAL_RENDER_TIMEOUT_MS);

      if (format === PNG_FORMAT) {
        await page.exposeFunction('savePNG', (content, filename) => {
          console.log(' - ' + filename);
          const data = content.replace(/^data:image\/png;base64,/, '');
          fs.writeFileSync(filename, data, 'base64');
        });
      }

      const views = await page.evaluate(() => {
        return structurizr.scripting.getViews();
      });

      console.log(' - Starting export');

      for (const view of views) {
        await changeViewAndWait(page, view.key, VIEW_RENDER_TIMEOUT_MS);

        if (format === SVG_FORMAT) {
          const diagramFilename = view.key + '.svg';
          const diagramKeyFilename = view.key + '-key.svg';

          const svgForDiagram = await page.evaluate(() => {
            return structurizr.scripting.exportCurrentDiagramToSVG({ includeMetadata: true });
          });
          console.log(' - ' + diagramFilename);
          fs.writeFileSync(diagramFilename, svgForDiagram);

          if (view.type !== IMAGE_VIEW_TYPE) {
            const svgForKey = await page.evaluate(() => {
              return structurizr.scripting.exportCurrentDiagramKeyToSVG();
            });
            console.log(' - ' + diagramKeyFilename);
            fs.writeFileSync(diagramKeyFilename, svgForKey);
          }
        } else {
          const diagramFilename = view.key + '.png';
          const diagramKeyFilename = view.key + '-key.png';

          const pngForDiagram = await page.evaluate(() => {
            return new Promise((resolve) => {
              structurizr.scripting.exportCurrentDiagramToPNG({ includeMetadata: true, crop: false }, (png) => {
                resolve(png);
              });
            });
          });
          const pngData = pngForDiagram.replace(/^data:image\/png;base64,/, '');
          console.log(' - ' + diagramFilename);
          fs.writeFileSync(diagramFilename, pngData, 'base64');

          if (view.type !== IMAGE_VIEW_TYPE) {
            const pngForKey = await page.evaluate(() => {
              return new Promise((resolve) => {
                structurizr.scripting.exportCurrentDiagramKeyToPNG((png) => {
                  resolve(png);
                });
              });
            });
            const keyPngData = pngForKey.replace(/^data:image\/png;base64,/, '');
            console.log(' - ' + diagramKeyFilename);
            fs.writeFileSync(diagramKeyFilename, keyPngData, 'base64');
          }
        }
      }

      console.log(' - Finished');
      await browser.close();
    })();
JS

    cat > "$NGINX_CONF_FILE" <<'NGINX'
server {
    listen 8080;
    client_header_buffer_size 32k;
    large_client_header_buffers 8 64k;

    location /mermaid/ {
        proxy_pass http://mermaid:3000/;
    }


    location /plantuml/ {
        proxy_pass http://plantuml:8080/;
    }
}
NGINX

    cat > "$COMPOSE_FILE" <<YAML
name: structurizr
services:
  structurizr-lite:
    image: structurizr/lite:2025.11.01
    user: "\${HOST_UID:-1000}:\${HOST_GID:-1000}"
    ports:
      - "${HOST_PORT}:8080"
    volumes:
      - \${WORKSPACES_DIR:-./workspaces}:/usr/local/structurizr

  structurizr-cli:
    image: structurizr/cli:2025.11.01
    user: "\${HOST_UID:-1000}:\${HOST_GID:-1000}"
    working_dir: /usr/local/structurizr
    volumes:
      - \${WORKSPACES_DIR:-./workspaces}:/usr/local/structurizr

  mermaid:
    image: ghcr.io/jihchi/mermaid.ink:latest
    environment:
      CI: "true"

  plantuml:
    image: plantuml/plantuml-server:jetty

  gateway:
    image: nginx:1.27-alpine
    depends_on:
      - structurizr-lite
      - mermaid
      - plantuml
    ports:
      - "${GATEWAY_PORT}:8080"
    volumes:
      - ${NGINX_CONF_FILE}:/etc/nginx/conf.d/default.conf:ro

  puppeteer:
    build:
      context: ..
      dockerfile_inline: |
        FROM node:20-bookworm

        ENV PUPPETEER_CACHE_DIR=/opt/puppeteer/.cache/puppeteer

        RUN apt-get update \\
            && apt-get install -y --no-install-recommends \\
                ca-certificates \\
                fonts-dejavu-core \\
                fonts-liberation \\
                fonts-noto-core \\
                libasound2 \\
                libatk-bridge2.0-0 \\
                libatk1.0-0 \\
                libc6 \\
                libcairo2 \\
                libcups2 \\
                libdbus-1-3 \\
                libexpat1 \\
                libfontconfig1 \\
                libgbm1 \\
                libglib2.0-0 \\
                libgtk-3-0 \\
                libnspr4 \\
                libnss3 \\
                libpango-1.0-0 \\
                libpangocairo-1.0-0 \\
                libstdc++6 \\
                libx11-6 \\
                libx11-xcb1 \\
                libxcb1 \\
                libxcomposite1 \\
                libxcursor1 \\
                libxdamage1 \\
                libxext6 \\
                libxfixes3 \\
                libxi6 \\
                libxrandr2 \\
                libxrender1 \\
                libxss1 \\
                libxtst6 \\
            && rm -rf /var/lib/apt/lists/*

        WORKDIR /opt/puppeteer
        COPY ./structurizr/.export-diagrams.generated.js /opt/puppeteer/export-diagrams.js

        RUN npm init -y >/dev/null 2>&1 \\
            && npm install puppeteer fs pako \\
            && chmod -R a+rX /opt/puppeteer/.cache
    user: "\${HOST_UID:-1000}:\${HOST_GID:-1000}"
    working_dir: /opt/puppeteer
YAML
}

ensure_compose_file() {
    if [[ -z "${COMPOSE_FILE:-}" ]]; then
        create_compose_file
    fi
}

usage() {
    cat <<'USAGE'
Usage:
  $0 up [-p|--port <host_port>]
  $0 down [-p|--port <host_port>]
  $0 export -f|--format <all|png|svg|mermaid|plantuml|plantuml/c4plantuml|static> [-d|--dir <output_dir>]
  $0 sync-docs [-o|--output <pdf_output_dir>]
  $0 init [--force] [target_dir]
  $0 sync-diagrams
  $0 reload-diagrams
  $0 render-pdf [-o|--output <pdf_output_dir>]
  $0 check-sync
  $0 self-test [-p|--port <host_port>] [-d|--dir <output_dir>]

Commands:
  up        Start Structurizr Lite in detached mode and print browser URL
  down      Stop services started by this script
  export    Export by format:
            - png/svg: via puppeteer service
            - mermaid/plantuml/plantuml/c4plantuml/static: via structurizr/cli
            - all: exports png + svg + mermaid + static + plantuml + c4plantuml
  sync-docs      Export diagrams + cleanup + validate markdown links + render PDFs
  init           Initialize minimal architecture docs scaffold in target_dir and run sync
  sync-diagrams  sync-docs without PDF rendering
  reload-diagrams Re-export Structurizr SVG diagrams only
  render-pdf     Validate markdown image links and render PDFs
  check-sync     Validate current docs and detect if synchronization is required
  self-test      Smoke test of sync commands + low-level export commands
USAGE
}

require_format() {
    local value="$1"
    local hint="$2"
    if [[ -z "$value" ]]; then
        echo "Format is required: $hint"
        exit 1
    fi
}

prepare_output_dir() {
    local dir="$1"
    rm -rf "$dir"
    mkdir -p "$dir"
    readlink -f "$dir"
}

ensure_dir() {
    local dir="$1"
    mkdir -p "$dir"
    readlink -f "$dir"
}

sync_changed_files() {
    local src_dir="$1"
    local dst_dir="$2"
    local src_file
    local rel_path
    local dst_file
    local src_source
    local dst_source
    local created=0
    local updated=0

    dst_dir=$(ensure_dir "$dst_dir")

    # Pass 1: sync rendered artifacts first, while destination sources still represent previous state.
    while IFS= read -r src_file; do
        if [[ "$src_file" == *.mmd || "$src_file" == *.puml ]]; then
            continue
        fi

        rel_path="${src_file#"$src_dir"/}"
        dst_file="$dst_dir/$rel_path"
        mkdir -p "$(dirname "$dst_file")"

        if [[ "$src_file" == *.svg ]]; then
            src_source=$(resolve_code_diagram_source_for_svg "$src_file" || true)
            dst_source=$(resolve_code_diagram_source_for_svg "$dst_file" || true)
            # Keep source lookup for diagnostics, but never skip SVG sync based only on source equality.
            # Renderer/theme/font changes must propagate even when .mmd/.puml files are unchanged.
            : "${src_source:-}" "${dst_source:-}"
        fi

        if [[ ! -f "$dst_file" ]]; then
            cp "$src_file" "$dst_file"
            created=$((created + 1))
            continue
        fi

        if ! files_equal_ignoring_metadata "$src_file" "$dst_file"; then
            cp "$src_file" "$dst_file"
            updated=$((updated + 1))
        fi
    done < <(find "$src_dir" -type f | sort)

    # Pass 2: sync source files themselves (.mmd/.puml).
    while IFS= read -r src_file; do
        if [[ "$src_file" != *.mmd && "$src_file" != *.puml ]]; then
            continue
        fi

        rel_path="${src_file#"$src_dir"/}"
        dst_file="$dst_dir/$rel_path"
        mkdir -p "$(dirname "$dst_file")"

        if [[ ! -f "$dst_file" ]]; then
            cp "$src_file" "$dst_file"
            created=$((created + 1))
            continue
        fi

        if ! cmp -s "$src_file" "$dst_file"; then
            cp "$src_file" "$dst_file"
            updated=$((updated + 1))
        fi
    done < <(find "$src_dir" -type f | sort)

    echo "Applied incremental update: created $created file(s), updated $updated file(s)"
}

ensure_pdf_output_dir() {
    mkdir -p "$PDF_OUTPUT_DIR"
    PDF_OUTPUT_DIR=$(readlink -f "$PDF_OUTPUT_DIR")
}

ensure_markdown_files() {
    mapfile -t MARKDOWN_FILES < <(find "$ARCH_DOCS_DIR" -type f -name '*.md' | sort)
    if [[ ${#MARKDOWN_FILES[@]} -eq 0 ]]; then
        echo "No markdown files found in $ARCH_DOCS_DIR"
        exit 1
    fi
}

collect_markdown_image_refs() {
    local markdown_file="$1"
    perl -ne 'while (/!\[[^\]]*\]\(([^)]+)\)/g) { print "$1\n" }' "$markdown_file"
}

normalize_markdown_image_ref() {
    local raw_ref="$1"
    local ref

    ref=$(printf '%s' "$raw_ref" | sed -E 's/^\s+|\s+$//g')
    ref=${ref%%#*}
    ref=${ref%%\?*}
    ref=${ref%% *}

    if [[ "$ref" == '<'*'>' ]]; then
        ref="${ref#<}"
        ref="${ref%>}"
    fi

    printf '%s' "$ref"
}

is_local_image_ref() {
    local ref="$1"
    case "$ref" in
        http://*|https://*|data:*|file://*) return 1 ;;
    esac
    return 0
}

resolve_ref_path() {
    local markdown_file="$1"
    local ref="$2"
    local markdown_dir

    markdown_dir=$(dirname "$markdown_file")

    if [[ "$ref" == /* ]]; then
        printf '%s' "$ref"
    else
        printf '%s' "$markdown_dir/$ref"
    fi
}

collect_referenced_exported_images() {
    local output_file="$1"
    local markdown_file
    local raw_ref
    local ref
    local resolved
    local rel_path

    : > "$output_file"

    for markdown_file in "${MARKDOWN_FILES[@]}"; do
        while IFS= read -r raw_ref; do
            ref=$(normalize_markdown_image_ref "$raw_ref")
            if [[ -z "$ref" ]] || ! is_local_image_ref "$ref"; then
                continue
            fi

            resolved=$(resolve_ref_path "$markdown_file" "$ref")
            if [[ "$resolved" == "$IMAGES_DIR"/* && "$resolved" == *.svg ]]; then
                rel_path="${resolved#"$IMAGES_DIR"/}"
                printf '%s\n' "$rel_path" >> "$output_file"
            fi
        done < <(collect_markdown_image_refs "$markdown_file")
    done

    sort -u "$output_file" -o "$output_file"
}

prune_unreferenced_exported_images() {
    local refs_file
    local image_file
    local rel_path
    local removed=0

    refs_file=$(mktemp /tmp/arch-docs-image-refs-XXXXXX)
    collect_referenced_exported_images "$refs_file"

    while IFS= read -r image_file; do
        rel_path="${image_file#"$IMAGES_DIR"/}"
        if ! grep -Fxq "$rel_path" "$refs_file"; then
            rm -f "$image_file"
            removed=$((removed + 1))
            echo "Removed unreferenced exported image: $image_file"
        fi
    done < <(find "$IMAGES_DIR" -type f -name '*.svg' | sort)

    echo "Cleanup complete: removed $removed unreferenced exported image(s)"
    rm -f "$refs_file"
}

validate_markdown_image_links() {
    local markdown_file="$1"
    local raw_ref
    local ref
    local resolved
    local has_errors=0

    while IFS= read -r raw_ref; do
        ref=$(normalize_markdown_image_ref "$raw_ref")

        if [[ -z "$ref" ]] || ! is_local_image_ref "$ref"; then
            continue
        fi

        resolved=$(resolve_ref_path "$markdown_file" "$ref")

        if [[ ! -f "$resolved" ]]; then
            echo "Missing image reference: $ref"
            echo "  markdown: $markdown_file"
            echo "  expected: $resolved"
            has_errors=1
        fi
    done < <(collect_markdown_image_refs "$markdown_file")

    return "$has_errors"
}

validate_all_markdown_image_links() {
    local markdown_file
    local validation_failed=0

    for markdown_file in "${MARKDOWN_FILES[@]}"; do
        if ! validate_markdown_image_links "$markdown_file"; then
            validation_failed=1
        fi
    done

    if [[ "$validation_failed" -ne 0 ]]; then
        echo "Image validation failed: one or more markdown image references are missing on disk"
        return 1
    fi

    return 0
}

render_pdf_via_chrome() {
    local markdown_file="$1"
    local pdf_file="$2"
    local markdown_dir
    local tmp_html
    local tmp_css

    markdown_dir=$(dirname "$markdown_file")
    tmp_html=$(mktemp "$markdown_dir/.arch-docs-XXXXXX.html")
    tmp_css=$(mktemp "$markdown_dir/.arch-docs-XXXXXX.css")

    cat > "$tmp_css" <<'CSS'
img {
  max-width: 100% !important;
  max-height: calc(100vh - 3cm) !important;
  width: auto !important;
  height: auto !important;
  object-fit: contain;
  page-break-inside: avoid;
}
figure {
  page-break-inside: avoid;
}
CSS

    pandoc "$markdown_file" \
        --from gfm \
        --to html5 \
        --standalone \
        --css "$tmp_css" \
        --metadata title="$(basename "$markdown_file" .md)" \
        --resource-path "$ARCH_DOCS_DIR:$markdown_dir" \
        --output "$tmp_html"

    google-chrome \
        --headless \
        --disable-gpu \
        --no-sandbox \
        --allow-file-access-from-files \
        --print-to-pdf="$pdf_file" \
        "file://$tmp_html" >/dev/null 2>&1

    rm -f "$tmp_html" "$tmp_css"
}

render_pdf_via_pandoc_latex() {
    local markdown_file="$1"
    local pdf_file="$2"
    local markdown_dir
    local tmp_header

    markdown_dir=$(dirname "$markdown_file")
    tmp_header=$(mktemp "$markdown_dir/.arch-docs-XXXXXX.tex")

    cat > "$tmp_header" <<'TEX'
\usepackage{graphicx}
\setkeys{Gin}{width=\linewidth,height=0.9\textheight,keepaspectratio}
TEX

    pandoc "$markdown_file" \
        --from gfm \
        --metadata title="$(basename "$markdown_file" .md)" \
        --resource-path "$ARCH_DOCS_DIR" \
        --pdf-engine=xelatex \
        --variable geometry:margin=12mm \
        --variable fontsize=11pt \
        --variable papersize=a4 \
        --variable mainfont="DejaVu Serif" \
        --variable sansfont="DejaVu Sans" \
        --variable monofont="DejaVu Sans Mono" \
        --include-in-header "$tmp_header" \
        --standalone \
        --output "$pdf_file"

    rm -f "$tmp_header"
}

render_pdf() {
    local markdown_file="$1"
    local pdf_file="$2"

    if command -v pandoc >/dev/null 2>&1 && command -v google-chrome >/dev/null 2>&1; then
        render_pdf_via_chrome "$markdown_file" "$pdf_file"
        return
    fi

    if command -v pandoc >/dev/null 2>&1 && command -v xelatex >/dev/null 2>&1; then
        render_pdf_via_pandoc_latex "$markdown_file" "$pdf_file"
        return
    fi

    echo "Cannot render PDF for $markdown_file: required tools are missing (pandoc + google-chrome or pandoc + xelatex)"
    exit 1
}

render_all_pdfs() {
    local markdown_file
    local rel_path
    local pdf_rel_path
    local pdf_file

    for markdown_file in "${MARKDOWN_FILES[@]}"; do
        rel_path="${markdown_file#"$ARCH_DOCS_DIR"/}"
        pdf_rel_path="${rel_path%.md}.pdf"
        pdf_file="$PDF_OUTPUT_DIR/$pdf_rel_path"

        mkdir -p "$(dirname "$pdf_file")"

        echo "  - $rel_path -> $pdf_file"
        render_pdf "$markdown_file" "$pdf_file"
    done
}

parse_port_opts() {
    local port="$HOST_PORT_DEFAULT"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -p|--port)
                if [[ -z "${2:-}" ]]; then
                    echo "Port value is required after $1"
                    exit 1
                fi
                port="$2"
                shift 2
                ;;
            *)
                echo "Unknown option $1"
                usage
                exit 1
                ;;
        esac
    done

    if ! [[ "$port" =~ ^[0-9]+$ ]] || ((port < 1 || port > 65535)); then
        echo "Invalid port: $port"
        exit 1
    fi

    HOST_PORT="$port"
}

compose() {
    ensure_compose_file
    local workspaces_dir_env="${COMPOSE_WORKSPACES_DIR:-./workspaces}"

    # In CI we use DOCKER_HOST=tcp://docker:2375 (DinD).
    # For local runs this value is invalid, so fall back to the local docker socket.
    if [[ "${CI:-}" != "true" && "${DOCKER_HOST:-}" == "tcp://docker:2375" ]]; then
        HOST_UID="$(id -u)" HOST_GID="$(id -g)" WORKSPACES_DIR="$workspaces_dir_env" DOCKER_HOST="" DOCKER_TLS_CERTDIR="" docker compose \
            --project-directory "$STRUCTURIZR_DIR" \
            -f "$COMPOSE_FILE" "$@"
        return
    fi

    HOST_UID="$(id -u)" HOST_GID="$(id -g)" WORKSPACES_DIR="$workspaces_dir_env" docker compose \
        --project-directory "$STRUCTURIZR_DIR" \
        -f "$COMPOSE_FILE" "$@"
}

export_cli() {
    local output_format="$1"
    local output_dir="$2"

    output_dir=$(prepare_output_dir "$output_dir")
    compose run --rm \
        -v "$output_dir:/tmp/exported" structurizr-cli \
        export -f "$output_format" -w workspace.dsl -o /tmp/exported
}

wait_lite_ready() {
    compose run --rm puppeteer node -e '
  const url = "http://structurizr-lite:8080/workspace/diagrams";
const timeoutMs = 60000;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

(async () => {
  const started = Date.now();
  while (Date.now() - started < timeoutMs) {
    try {
      const res = await fetch(url);
      if (res.ok) {
        const text = await res.text();
        if (text.includes("structurizr.scripting")) {
          process.exit(0);
        }
      }
    } catch {}
    await sleep(1000);
  }
  console.error("Structurizr Lite is not reachable within 60s at http://structurizr-lite:8080/workspace/diagrams");
  process.exit(1);
})();
'
}

wait_gateway_ready() {
    compose run --rm puppeteer node -e '
  const url = "http://gateway:8080/mermaid/";
  const timeoutMs = 60000;
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

  (async () => {
    const started = Date.now();
    while (Date.now() - started < timeoutMs) {
      try {
        const res = await fetch(url);
        if (res.ok || res.status === 404) {
          process.exit(0);
        }
      } catch {}
      await sleep(1000);
    }
    console.error("Gateway is not reachable within 60s at http://gateway:8080");
    process.exit(1);
  })();
'
}

render_referenced_code_diagrams_via_gateway() {
    local output_format="$1"
    local workspace_root_dir="$2"
    local output_dir="$3"

    compose run --rm \
        -v "$workspace_root_dir:/tmp/workspaces:ro" \
        -v "$output_dir:/tmp/exported" \
        puppeteer node -e '
  const fs = require("fs");
  const path = require("path");
  const zlib = require("zlib");
  const pako = require("pako");

  const format = process.argv[1];
  const workspaceRoot = "/tmp/workspaces";
  const workspaceDsl = path.join(workspaceRoot, "workspace.dsl");
  const outputRoot = "/tmp/exported";
  const mermaidEndpoint = format === "svg" ? "svg" : "img";

  const sanitizeRef = (raw) => raw.split("#")[0].trim();

  const extractRefs = (dsl) => {
    const refs = [];
    for (const line of dsl.split(/\r?\n/)) {
      const trimmed = line.trim();
      if (!trimmed || trimmed.startsWith("//")) continue;
      const m = trimmed.match(/^(mermaid|plantuml)\s+([^\s]+)\s*$/);
      if (!m) continue;
      refs.push({ type: m[1], relPath: sanitizeRef(m[2]) });
    }
    return refs;
  };

  const base64UrlFromBuffer = (buf) =>
    Buffer.from(buf).toString("base64").replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");

  const encodePlantUml = (text) => {
    const compressed = zlib.deflateRawSync(Buffer.from(text, "utf8"));
    const chars = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-_";
    let out = "";

    const append3 = (b1, b2, b3) => {
      const c1 = b1 >> 2;
      const c2 = ((b1 & 0x3) << 4) | (b2 >> 4);
      const c3 = ((b2 & 0xf) << 2) | (b3 >> 6);
      const c4 = b3 & 0x3f;
      out += chars[c1] + chars[c2] + chars[c3] + chars[c4];
    };

    for (let i = 0; i < compressed.length; i += 3) {
      const b1 = compressed[i];
      const b2 = i + 1 < compressed.length ? compressed[i + 1] : 0;
      const b3 = i + 2 < compressed.length ? compressed[i + 2] : 0;
      append3(b1, b2, b3);
    }

    return out;
  };

  (async () => {
    if (!fs.existsSync(workspaceDsl)) {
      console.error(`workspace.dsl not found at ${workspaceDsl}`);
      process.exit(1);
    }

    const dsl = fs.readFileSync(workspaceDsl, "utf8");
    const refs = extractRefs(dsl);

    for (const ref of refs) {
      const sourcePath = path.join(workspaceRoot, ref.relPath);
      if (!fs.existsSync(sourcePath)) {
        console.warn(` - Skip missing ${ref.type} source: ${ref.relPath}`);
        continue;
      }

      const source = fs.readFileSync(sourcePath, "utf8");
      let url;
      if (ref.type === "mermaid") {
        const needHtmlLabels = format === "svg";
        const payload = JSON.stringify({
          code: source,
          mermaid: {
            theme: "default",
            fontFamily: "Noto Sans, DejaVu Sans, Arial, Helvetica, sans-serif",
            htmlLabels: needHtmlLabels,
            securityLevel: "loose",
            flowchart: {
              htmlLabels: needHtmlLabels,
              curve: "linear",
              useMaxWidth: false,
            },
          },
        });
        const encoded = base64UrlFromBuffer(pako.deflate(payload, { level: 9 }));
        url = `http://gateway:8080/mermaid/${mermaidEndpoint}/pako:${encoded}`;
      } else {
        const encoded = encodePlantUml(source);
        url = `http://gateway:8080/plantuml/${format}/${encoded}`;
      }

      const outRel = ref.relPath.replace(/\.[^/.]+$/, "") + `.${format}`;
      const outPath = path.join(outputRoot, outRel);
      fs.mkdirSync(path.dirname(outPath), { recursive: true });

      const res = await fetch(url);
      if (!res.ok) {
        const body = await res.text();
        throw new Error(`Failed to render ${ref.type} ${ref.relPath}: HTTP ${res.status}; ${body.slice(0, 500)}`);
      }

      let body = Buffer.from(await res.arrayBuffer()).toString("utf8");
      if (ref.type === "plantuml" && body.startsWith("<?plantuml")) {
        // PlantUML server may prepend processing metadata before SVG XML; strip it.
        const svgStart = body.indexOf("<svg");
        if (svgStart >= 0) {
          body = body.slice(svgStart);
        }
      }

      fs.writeFileSync(outPath, body, "utf8");
      console.log(` - rendered ${ref.type}: ${outRel}`);
    }
  })().catch((err) => {
    console.error(err.message || err);
    process.exit(1);
  });
' "$output_format"
}

export_images() {
    local output_format="$1"
    local output_dir="$2"
    local incremental="${3:-0}"
    local workspaces_dir="$STRUCTURIZR_DIR/workspaces"

    if [[ "$incremental" -eq 0 ]]; then
        output_dir=$(prepare_output_dir "$output_dir")
    else
        output_dir=$(ensure_dir "$output_dir")
    fi

    (
        set -e

        local temp_workspaces_dir
        local workspace_file
        local temp_export_dir

        # Export from an isolated workspace copy to avoid mutating tracked files.
        temp_workspaces_dir=$(mktemp -d /tmp/workspaces.export-XXXXXX)
        temp_export_dir=$(mktemp -d /tmp/structurizr-export-XXXXXX)
        cp -a "$workspaces_dir/." "$temp_workspaces_dir/"
        workspace_file="$temp_workspaces_dir/workspace.dsl"
        COMPOSE_WORKSPACES_DIR="$temp_workspaces_dir"
        trap 'COMPOSE_WORKSPACES_DIR=""; rm -rf "$temp_workspaces_dir" "$temp_export_dir"' EXIT

        sed -i \
            -e 's|"mermaid.url" "http://localhost:8080/mermaid"|"mermaid.url" "http://gateway:8080/mermaid"|' \
            -e 's|"plantuml.url" "http://localhost:8080/plantuml"|"plantuml.url" "http://gateway:8080/plantuml"|' \
            "$workspace_file"

        # Start all rendering dependencies before running browser export.
        compose up -d structurizr-lite mermaid plantuml gateway >/dev/null
        wait_lite_ready
        wait_gateway_ready
        compose build puppeteer >/dev/null

        compose run --rm \
            -w /tmp/exported \
            -v "$temp_export_dir:/tmp/exported" puppeteer \
            node /opt/puppeteer/export-diagrams.js "http://structurizr-lite:8080/workspace/diagrams" "$output_format"

        # Render referenced Mermaid/PlantUML sources through gateway as image files.
        render_referenced_code_diagrams_via_gateway "$output_format" "$temp_workspaces_dir" "$temp_export_dir"

        # Keep Mermaid/PlantUML source files alongside exported diagrams for traceability.
        if [[ -d "$temp_workspaces_dir/code-diagrams" ]]; then
            mkdir -p "$temp_export_dir/code-diagrams"
            cp -a "$temp_workspaces_dir/code-diagrams/." "$temp_export_dir/code-diagrams/"
        fi

        if [[ "$incremental" -eq 1 ]]; then
            sync_changed_files "$temp_export_dir" "$output_dir"
        else
            rm -rf "$output_dir"
            mv "$temp_export_dir" "$output_dir"
        fi
    )
}
cmd_up() {
    parse_port_opts "$@"
    compose up -d structurizr-lite mermaid plantuml gateway
    echo "Open Structurizr Lite: http://localhost:${HOST_PORT}"
    echo "Gateway for Mermaid/PlantUML: http://localhost:${GATEWAY_PORT}"
}

cmd_down() {
    parse_port_opts "$@"
    compose down
}

cmd_export() {
    local output_format=""
    local output_dir="./exported"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -f|--format)
                output_format="$2"
                shift 2
                ;;
            -d|--dir)
                output_dir="$2"
                shift 2
                ;;
            *)
                echo "Unknown option $1"
                usage
                exit 1
                ;;
        esac
    done

    require_format "$output_format" "-f|--format <all|png|svg|...>"

    case "$output_format" in
        png|svg)
            export_images "$output_format" "$output_dir"
            ;;
        mermaid|plantuml|plantuml/c4plantuml|static)
            export_cli "$output_format" "$output_dir"
            ;;
        all)
            export_images png "$output_dir/png"
            export_images svg "$output_dir/svg"
            export_cli mermaid "$output_dir/mermaid"
            export_cli static "$output_dir/html"
            export_cli plantuml "$output_dir/plantuml"
            export_cli plantuml/c4plantuml "$output_dir/c4plantuml"
            ;;
        *)
            echo "Unsupported format: $output_format"
            echo "Supported formats: all, png, svg, mermaid, plantuml, plantuml/c4plantuml, static"
            exit 1
            ;;
    esac
}

init_arch_dirs() {
    mkdir -p "$STRUCTURIZR_DIR/workspaces/images"
    mkdir -p "$STRUCTURIZR_DIR/workspaces/code-diagrams"
    mkdir -p "$ARCH_DOCS_DIR"
}

write_if_absent() {
    local file_path="$1"
    local content="$2"

    if [[ -e "$file_path" ]]; then
        return
    fi

    mkdir -p "$(dirname "$file_path")"
    printf '%s' "$content" > "$file_path"
}

init_workspace_dsl_content() {
    cat <<'DSL'
workspace {
    model {
        user = person "User" "System user"

        docs = softwareSystem "Architecture Docs Sample" "Sample system to demonstrate C4 views" {
            web = container "Web App" "Serves user interface" "Python"

            api = container "API" "Business logic and orchestration" "Python" {
                auth = component "Auth Component" "Authentication and authorization" "FastAPI dependency"
                usecase = component "Use Case Component" "Coordinates core use-cases" "Python"
            }

            db = container "Database" "Stores domain data" "PostgreSQL" {
                tags "Database"
            }
        }

        user -> web "Uses"
        web -> api "Calls REST API"
        api -> db "Reads/writes"
        usecase -> auth "Checks access"
        usecase -> db "Loads/stores data"

        deployment = deploymentEnvironment "development" {
            deploymentNode "k8s" "Kubernetes" {
                deploymentNode "namespace" "prod" {
                    containerInstance web
                    containerInstance api
                    containerInstance db
                }
            }
        }
    }

    views {
        properties {
            "mermaid.url" "http://localhost:8080/mermaid"
            "mermaid.format" "svg"
            "plantuml.url" "http://localhost:8080/plantuml"
            "plantuml.format" "svg"
        }

        systemLandscape "System_Landscape" "System landscape" {
            include *
            autoLayout lr
        }

        container docs "Container_View" "Container view" {
            include *
            autoLayout lr
        }

        component api "API_Component_View" "Component view for API" {
            include *
            autoLayout lr
        }

        dynamic docs "Sample_Dynamic" "Dynamic view" {
            user -> web "Open app"
            web -> api "Request data"
            api -> db "Load data"
            autoLayout lr
        }

        deployment * development {
            include *
            autoLayout lr
        }

        image docs "Sample_Mermaid" {
            title "Example external mermaid diagram"
            mermaid code-diagrams/sample-mermaid.mmd
        }

        image docs "Sample_Plantuml" {
            title "Example external plantuml diagram"
            plantuml code-diagrams/sample-plantuml.puml
        }

        styles {
            element "Person" {
                shape Person
                background #005f73
                color #ffffff
            }
            element "Software System" {
                background #0a9396
                color #ffffff
            }
            element "Container" {
                background #94d2bd
                color #001219
            }
            element "Component" {
                background #e9d8a6
                color #001219
            }
            element "Database" {
                shape Cylinder
            }

            theme "https://static.structurizr.com/themes/microsoft-azure-2021.01.26/theme.json"
            element "Container" {
                icon images/sample-icon.svg
            }
        }
    }
}
DSL
}

init_structurizr_readme_content() {
    cat <<'MD'
# Structurizr Workspace

Содержимое:
- `workspaces/workspace.dsl` — источник истины для C4-диаграмм.
- `workspaces/images/` — локальные изображения для стилей/иконок.
- `workspaces/code-diagrams/` — примеры Mermaid и PlantUML диаграмм, используемых в image views.

Изменения диаграмм вносятся в `workspace.dsl`.
MD
}

init_architecture_md_content() {
    cat <<'MD'
# Architecture

Минимальный пример архитектурного документа.

## C4: System Landscape

![System Landscape](images/structurizr/System_Landscape.svg)

## C4: Container

![Container View](images/structurizr/Container_View.svg)

## C4: Component

![API Component View](images/structurizr/API_Component_View.svg)

## C4: Dynamic

![Dynamic View](images/structurizr/Sample_Dynamic.svg)

## C4: Deployment

![Deployment View](images/structurizr/Deployment-001.svg)

MD
}

init_arch_readme_content() {
    cat <<'MD'
# Правила работы с архитектурной документацией

Этот файл — основной регламент по сопровождению документации в этой папке.

## Структура

- `arch-docs/` — архитектурные материалы (`*.md`) и производные артефакты (`images/`, `output/`).
- `structurizr/` — исходники архитектуры в Structurizr DSL.
- `structurizr.sh` — основной скрипт синхронизации и проверки документации.

## Источник истины

1. Источник истины для архитектурных диаграмм: `structurizr/workspaces/workspace.dsl`.
2. Файл `structurizr/workspaces/workspace.json` хранит ручное расположение элементов в Structurizr Lite.
3. Экспортированные изображения и PDF — производные артефакты, пересобираются скриптами.

## Обязательные правила изменений

1. Любые изменения архитектуры начинаются с правок в `workspace.dsl`.
2. После изменения DSL обязательно запускать синхронизацию документации.
3. В markdown допускаются только валидные ссылки на изображения.
4. Неиспользуемые экспортированные изображения должны удаляться из `arch-docs/images/structurizr`.
5. Коммитить изменения атомарно: DSL + markdown + актуальные экспортированные артефакты.

## Базовый workflow

Рабочая папка: `docs/arch`.

```bash
# инициализация минимального шаблона в текущей папке docs/arch
./structurizr.sh init

# инициализация в отдельной папке (скрипт будет скопирован в ее корень)
./structurizr.sh init /path/to/arch

# полный pipeline
./structurizr.sh sync-docs

# синхронизация только диаграмм (без PDF)
./structurizr.sh sync-diagrams
```

Команда выполняет:
1. Экспорт SVG-диаграмм из Structurizr.
2. Очистку неиспользуемых экспортированных изображений.
3. Валидацию ссылок на изображения в markdown.
4. Рендер PDF для всех markdown-файлов в `arch-docs/output` (или в указанную папку).

## Полезные команды

```bash
# только переэкспорт диаграмм из Structurizr
./structurizr.sh reload-diagrams

# только рендер PDF (с предварительной валидацией ссылок на изображения)
./structurizr.sh render-pdf

# самопроверка pipeline
./structurizr.sh self-test
```

`self-test` выполняет smoke-проверку sync-команд и low-level export.

```bash
# работа со Structurizr напрямую
./structurizr.sh up
./structurizr.sh export -f all -d /tmp/structurizr_export
./structurizr.sh down
```

## Чеклист перед merge

- [ ] Обновлен `workspace.dsl`.
- [ ] Обновлен `workspace.json` (если менялся layout).
- [ ] Выполнен `./structurizr.sh sync-docs`.
- [ ] В markdown нет битых ссылок на изображения.
- [ ] Экспортированные изображения и PDF актуальны.
MD
}

init_sample_icon_content() {
    cat <<'SVG'
<svg xmlns="http://www.w3.org/2000/svg" width="128" height="128" viewBox="0 0 128 128">
  <rect x="8" y="8" width="112" height="112" rx="18" fill="#0a9396"/>
  <circle cx="64" cy="64" r="28" fill="#e9d8a6"/>
  <path d="M44 92h40" stroke="#001219" stroke-width="8" stroke-linecap="round"/>
</svg>
SVG
}

init_sample_mermaid_content() {
    cat <<'MMD'
graph LR
  U[User] --> W[Web App]
  W --> A[API]
  A --> D[(Database)]
MMD
}

init_sample_plantuml_content() {
    cat <<'PUML'
@startuml
actor User
rectangle "Web App" as Web
rectangle "API" as Api
database "Database" as Db

User --> Web
Web --> Api
Api --> Db
@enduml
PUML
}

cmd_init() {
    local force=0
    local pdf_file
    local target_dir=""
    local target_root
    local target_script
    local target_structurizr_dir
    local target_arch_docs_dir
    local prev_arch_root_dir
    local prev_structurizr_dir
    local prev_arch_docs_dir
    local prev_images_dir
    local prev_default_pdf_output_dir
    local prev_pdf_output_dir
    local prev_script_dir
    local source_script_dir

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --force)
                force=1
                shift
                ;;
            *)
                if [[ -z "$target_dir" ]]; then
                    target_dir="$1"
                    shift
                else
                    echo "Unknown option $1"
                    usage
                    exit 1
                fi
                ;;
        esac
    done

    # If target_dir is omitted, initialize in the current architecture root.
    if [[ -z "$target_dir" ]]; then
        target_root="$ARCH_ROOT_DIR"
    else
        mkdir -p "$target_dir"
        target_root=$(readlink -f "$target_dir")
    fi

    source_script_dir="$SCRIPT_DIR"
    target_script="$target_root/structurizr.sh"
    # Copy this script into the target root so the initialized folder is self-contained.
    cp "$0" "$target_script"
    chmod +x "$target_script"

    target_structurizr_dir="$target_root/structurizr"
    target_arch_docs_dir="$target_root/arch-docs"

    prev_arch_root_dir="$ARCH_ROOT_DIR"
    prev_structurizr_dir="$STRUCTURIZR_DIR"
    prev_arch_docs_dir="$ARCH_DOCS_DIR"
    prev_images_dir="$IMAGES_DIR"
    prev_default_pdf_output_dir="$DEFAULT_PDF_OUTPUT_DIR"
    prev_pdf_output_dir="$PDF_OUTPUT_DIR"
    prev_script_dir="$SCRIPT_DIR"

    # Rebind global paths so the existing sync pipeline works against target_root.
    ARCH_ROOT_DIR="$target_root"
    STRUCTURIZR_DIR="$target_structurizr_dir"
    ARCH_DOCS_DIR="$target_arch_docs_dir"
    IMAGES_DIR="$ARCH_DOCS_DIR/images/structurizr"
    DEFAULT_PDF_OUTPUT_DIR="$ARCH_DOCS_DIR/output"
    PDF_OUTPUT_DIR="$DEFAULT_PDF_OUTPUT_DIR"
    SCRIPT_DIR="$source_script_dir"
    COMPOSE_FILE=""
    NGINX_CONF_FILE=""
    COMPOSE_WORKSPACES_DIR=""

    init_arch_dirs

    if [[ "$force" -eq 1 ]]; then
        rm -f "$STRUCTURIZR_DIR/workspaces/workspace.dsl"
        rm -f "$STRUCTURIZR_DIR/README.md"
        rm -f "$ARCH_DOCS_DIR/architecture.md"
        rm -f "$ARCH_ROOT_DIR/README.md"
        rm -f "$STRUCTURIZR_DIR/workspaces/images/sample-icon.svg"
        rm -f "$STRUCTURIZR_DIR/workspaces/code-diagrams/sample-mermaid.mmd"
        rm -f "$STRUCTURIZR_DIR/workspaces/code-diagrams/sample-plantuml.puml"
    fi

    write_if_absent "$STRUCTURIZR_DIR/workspaces/workspace.dsl" "$(init_workspace_dsl_content)"
    write_if_absent "$STRUCTURIZR_DIR/README.md" "$(init_structurizr_readme_content)"
    write_if_absent "$ARCH_DOCS_DIR/architecture.md" "$(init_architecture_md_content)"
    write_if_absent "$ARCH_ROOT_DIR/README.md" "$(init_arch_readme_content)"
    write_if_absent "$STRUCTURIZR_DIR/workspaces/images/sample-icon.svg" "$(init_sample_icon_content)"
    write_if_absent "$STRUCTURIZR_DIR/workspaces/code-diagrams/sample-mermaid.mmd" "$(init_sample_mermaid_content)"
    write_if_absent "$STRUCTURIZR_DIR/workspaces/code-diagrams/sample-plantuml.puml" "$(init_sample_plantuml_content)"

    cmd_sync_docs

    # Stage generated artifacts in git, but keep PDFs unstaged by default.
    if git -C "$target_root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        git -C "$target_root" add structurizr arch-docs README.md structurizr.sh
        while IFS= read -r -d '' pdf_file; do
            git -C "$target_root" reset -q "$pdf_file" >/dev/null 2>&1 || true
        done < <(cd "$target_root" && find arch-docs/output -type f -name '*.pdf' -print0 2>/dev/null)
    fi

    ARCH_ROOT_DIR="$prev_arch_root_dir"
    STRUCTURIZR_DIR="$prev_structurizr_dir"
    ARCH_DOCS_DIR="$prev_arch_docs_dir"
    IMAGES_DIR="$prev_images_dir"
    DEFAULT_PDF_OUTPUT_DIR="$prev_default_pdf_output_dir"
    PDF_OUTPUT_DIR="$prev_pdf_output_dir"
    SCRIPT_DIR="$prev_script_dir"
}

normalize_svg_for_compare() {
    local input_file="$1"
    local output_file="$2"

    sed -E \
        -e 's/(Friday|Saturday|Sunday|Monday|Tuesday|Wednesday|Thursday), [A-Za-z]+ [0-9]{1,2}, [0-9]{4} at [0-9]{1,2}:[0-9]{2} [AP]M Coordinated Universal Time/<normalized-timestamp>/g' \
        -e 's/[[:space:]]+/ /g' \
        "$input_file" > "$output_file"
}

files_equal_ignoring_metadata() {
    local file_a="$1"
    local file_b="$2"
    local ext

    ext="${file_a##*.}"

    if [[ "$ext" == "svg" ]]; then
        local tmp_a
        local tmp_b

        tmp_a=$(mktemp /tmp/svg-cmp-a-XXXXXX)
        tmp_b=$(mktemp /tmp/svg-cmp-b-XXXXXX)

        normalize_svg_for_compare "$file_a" "$tmp_a"
        normalize_svg_for_compare "$file_b" "$tmp_b"

        if cmp -s "$tmp_a" "$tmp_b"; then
            rm -f "$tmp_a" "$tmp_b"
            return 0
        fi

        rm -f "$tmp_a" "$tmp_b"
        return 1
    fi

    cmp -s "$file_a" "$file_b"
}

resolve_code_diagram_source_for_svg() {
    local svg_path="$1"
    local base_path

    if [[ "$svg_path" != *.svg ]]; then
        return 1
    fi

    base_path="${svg_path%.svg}"
    if [[ -f "$base_path.mmd" ]]; then
        printf '%s\n' "$base_path.mmd"
        return 0
    fi

    if [[ -f "$base_path.puml" ]]; then
        printf '%s\n' "$base_path.puml"
        return 0
    fi

    return 1
}

run_diagram_sync_pipeline() {
    ensure_markdown_files

    echo "[1/3] Exporting Structurizr SVG diagrams"
    export_images svg "$IMAGES_DIR" 1

    echo "[2/3] Removing unreferenced exported images"
    prune_unreferenced_exported_images

    echo "[3/3] Validating image references in markdown files"
    validate_all_markdown_image_links

    echo "Done. Diagrams synced in $IMAGES_DIR"
}

run_sync_docs_pipeline() {
    ensure_pdf_output_dir

    run_diagram_sync_pipeline

    echo "[4/4] Rendering PDFs from markdown files in $ARCH_DOCS_DIR"
    render_all_pdfs

    echo "Done. PDFs saved to $PDF_OUTPUT_DIR"
}

cmd_render_pdf_docs() {
    ensure_pdf_output_dir
    ensure_markdown_files

    echo "[render-pdf 1/2] Validating image references in markdown files"
    validate_all_markdown_image_links

    echo "[render-pdf 2/2] Rendering PDFs from markdown files in $ARCH_DOCS_DIR"
    render_all_pdfs

    echo "Done. PDFs saved to $PDF_OUTPUT_DIR"
}

cmd_check_sync() {
    local needs_sync=0
    local markdown_file
    local rel_path
    local pdf_file
    local refs_file
    local tmp_export_dir
    local tmp_pdf_dir
    local image_name

    ensure_markdown_files

    echo "[check 1/4] Validate markdown image links"
    for markdown_file in "${MARKDOWN_FILES[@]}"; do
        if ! validate_markdown_image_links "$markdown_file"; then
            needs_sync=1
        fi
    done

    echo "[check 2/4] Check for unreferenced exported images"
    refs_file=$(mktemp /tmp/arch-docs-image-refs-XXXXXX)
    collect_referenced_exported_images "$refs_file"
    while IFS= read -r image_name; do
        local image_rel_path
        image_rel_path="${image_name#"$IMAGES_DIR"/}"
        if ! grep -Fxq "$image_rel_path" "$refs_file"; then
            echo "Needs sync: unreferenced exported image present: $image_name"
            needs_sync=1
        fi
    done < <(find "$IMAGES_DIR" -type f -name '*.svg' | sort)

    echo "[check 3/4] Compare referenced images with fresh export (temp)"
    tmp_export_dir=$(mktemp -d /tmp/structurizr-check-export-XXXXXX)
    export_images svg "$tmp_export_dir"

    while IFS= read -r image_name; do
        local current_image
        local fresh_image
        local current_source
        local fresh_source

        current_image="$IMAGES_DIR/$image_name"
        fresh_image="$tmp_export_dir/$image_name"

        current_source=$(resolve_code_diagram_source_for_svg "$current_image" || true)
        fresh_source=$(resolve_code_diagram_source_for_svg "$fresh_image" || true)

        if [[ -n "$current_source" || -n "$fresh_source" ]]; then
            if [[ -z "$current_source" ]]; then
                echo "Needs sync: missing Mermaid/PlantUML source for referenced diagram: $current_image"
                needs_sync=1
                continue
            fi

            if [[ -z "$fresh_source" ]]; then
                echo "Needs sync: source diagram is not produced by current export: $image_name"
                needs_sync=1
                continue
            fi

            if ! cmp -s "$current_source" "$fresh_source"; then
                echo "Needs sync: Mermaid/PlantUML source differs from current export: $image_name"
                needs_sync=1
            fi

            continue
        fi

        if [[ ! -f "$current_image" ]]; then
            echo "Needs sync: missing exported image: $current_image"
            needs_sync=1
            continue
        fi

        if [[ ! -f "$fresh_image" ]]; then
            echo "Needs sync: referenced image is not produced by current export: $image_name"
            needs_sync=1
            continue
        fi

        if ! files_equal_ignoring_metadata "$current_image" "$fresh_image"; then
            echo "Needs sync: exported image differs from current source: $image_name"
            needs_sync=1
        fi
    done < "$refs_file"

    echo "[check 4/4] Verify PDF rendering into temporary directory"
    tmp_pdf_dir=$(mktemp -d /tmp/arch-docs-check-pdf-XXXXXX)
    for markdown_file in "${MARKDOWN_FILES[@]}"; do
        rel_path="${markdown_file#"$ARCH_DOCS_DIR"/}"
        pdf_file="$tmp_pdf_dir/${rel_path%.md}.pdf"

        mkdir -p "$(dirname "$pdf_file")"
        if ! render_pdf "$markdown_file" "$pdf_file"; then
            echo "Needs sync: failed to render PDF for $rel_path"
            needs_sync=1
            continue
        fi

        if [[ ! -s "$pdf_file" ]]; then
            echo "Needs sync: rendered PDF is missing or empty for $rel_path"
            needs_sync=1
        fi
    done

    rm -f "$refs_file"
    rm -rf "$tmp_export_dir"
    rm -rf "$tmp_pdf_dir"

    if [[ "$needs_sync" -ne 0 ]]; then
        echo "Sync is required"
        return 1
    fi

    echo "Sync is not required"
    return 0
}

cmd_sync_docs() {
    echo "Running pre-check before sync"
    if cmd_check_sync; then
        ensure_pdf_output_dir
        ensure_markdown_files
        echo "Sync is not required, but PDFs will be refreshed"
        render_all_pdfs
        echo "Done. PDFs saved to $PDF_OUTPUT_DIR"
        return 0
    fi

    echo "Sync is required, running sync-docs pipeline"
    run_sync_docs_pipeline
}

cmd_sync_diagrams() {
    echo "Running pre-check before sync"
    if cmd_check_sync; then
        echo "Sync is not required"
        return 0
    fi

    echo "Sync is required, running diagram sync pipeline"
    run_diagram_sync_pipeline
}

cmd_reload_diagrams() {
    echo "Re-exporting Structurizr SVG diagrams to $IMAGES_DIR"
    export_images svg "$IMAGES_DIR" 1
}

cmd_self_test() {
    local output_dir
    local pdf_output_dir
    local check_rc
    local export_output_dir
    local port="$HOST_PORT_DEFAULT"
    local temp_root

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -p|--port)
                if [[ -z "${2:-}" ]]; then
                    echo "Port value is required after $1"
                    exit 1
                fi
                port="$2"
                shift 2
                ;;
            -d|--dir)
                if [[ -z "${2:-}" ]]; then
                    echo "Directory value is required after $1"
                    exit 1
                fi
                output_dir="$2"
                shift 2
                ;;
            *)
                echo "Unknown option $1"
                usage
                exit 1
                ;;
        esac
    done

    HOST_PORT="$port"
    if ! [[ "$HOST_PORT" =~ ^[0-9]+$ ]] || ((HOST_PORT < 1 || HOST_PORT > 65535)); then
        echo "Invalid port: $HOST_PORT"
        exit 1
    fi

    if [[ -z "${output_dir:-}" ]]; then
        output_dir=$(mktemp -d /tmp/arch-docs-self-test-XXXXXX)
    fi
    output_dir=$(prepare_output_dir "$output_dir")
    pdf_output_dir="$output_dir/pdfs"
    export_output_dir="$output_dir/exported"

    temp_root=$(mktemp -d /tmp/arch-docs-self-test-root-XXXXXX)

    (
        local prev_arch_root_dir="$ARCH_ROOT_DIR"
        local prev_structurizr_dir="$STRUCTURIZR_DIR"
        local prev_arch_docs_dir="$ARCH_DOCS_DIR"
        local prev_images_dir="$IMAGES_DIR"
        local prev_default_pdf_output_dir="$DEFAULT_PDF_OUTPUT_DIR"
        local prev_pdf_output_dir="$PDF_OUTPUT_DIR"
        local prev_script_dir="$SCRIPT_DIR"

        ARCH_ROOT_DIR="$temp_root"
        STRUCTURIZR_DIR="$ARCH_ROOT_DIR/structurizr"
        ARCH_DOCS_DIR="$ARCH_ROOT_DIR/arch-docs"
        IMAGES_DIR="$ARCH_DOCS_DIR/images/structurizr"
        DEFAULT_PDF_OUTPUT_DIR="$ARCH_DOCS_DIR/output"
        PDF_OUTPUT_DIR="$DEFAULT_PDF_OUTPUT_DIR"
        SCRIPT_DIR="$SCRIPT_DIR"
        COMPOSE_FILE=""
        NGINX_CONF_FILE=""
        COMPOSE_WORKSPACES_DIR=""

        if [[ ! -f "$STRUCTURIZR_DIR/workspaces/workspace.dsl" ]]; then
            cmd_init "$ARCH_ROOT_DIR"
        fi

        echo "[self-test] 1/11 syntax check"
        bash -n "$0"

        echo "[self-test] 2/11 check-sync smoke test"
        set +e
        cmd_check_sync
        check_rc=$?
        set -e
        if [[ "$check_rc" -ne 0 && "$check_rc" -ne 1 ]]; then
            echo "Self-test failed: check-sync returned unexpected code $check_rc"
            exit 1
        fi

        echo "[self-test] 3/11 reload-diagrams smoke test"
        cmd_reload_diagrams

        echo "[self-test] 4/11 sync-diagrams smoke test"
        run_diagram_sync_pipeline

        echo "[self-test] 5/11 render-pdf smoke test"
        PDF_OUTPUT_DIR="$pdf_output_dir"
        cmd_render_pdf_docs

        echo "[self-test] 6/11 sync-docs smoke test"
        PDF_OUTPUT_DIR="$pdf_output_dir"
        run_sync_docs_pipeline

        echo "[self-test] 7/11 start lite on port ${HOST_PORT}"
        compose down >/dev/null 2>&1 || true
        compose up -d structurizr-lite mermaid plantuml gateway >/dev/null

        echo "[self-test] 8/11 export all"
        cmd_export -f all -d "$export_output_dir"

        echo "[self-test] 9/11 verify sync artifacts"
        test -n "$(find "$IMAGES_DIR" -maxdepth 1 -name '*.svg' -print -quit)"
        test -n "$(find "$PDF_OUTPUT_DIR" -type f -name '*.pdf' -print -quit)"

        echo "[self-test] 10/11 verify export artifacts"
        test -n "$(find "$export_output_dir/png" -maxdepth 1 -name '*.png' -print -quit)"
        test -n "$(find "$export_output_dir/svg" -maxdepth 1 -name '*.svg' -print -quit)"
        test -n "$(find "$export_output_dir/mermaid" -maxdepth 1 -name '*.mmd' -print -quit)"
        test -f "$export_output_dir/html/workspace.js"
        test -n "$(find "$export_output_dir/plantuml" -maxdepth 1 -name '*.puml' -print -quit)"
        test -n "$(find "$export_output_dir/c4plantuml" -maxdepth 1 -name '*.puml' -print -quit)"

        echo "[self-test] 11/11 down"
        compose down >/dev/null

        echo "Self-test passed. PDF output: $PDF_OUTPUT_DIR; export artifacts: $export_output_dir"

        ARCH_ROOT_DIR="$prev_arch_root_dir"
        STRUCTURIZR_DIR="$prev_structurizr_dir"
        ARCH_DOCS_DIR="$prev_arch_docs_dir"
        IMAGES_DIR="$prev_images_dir"
        DEFAULT_PDF_OUTPUT_DIR="$prev_default_pdf_output_dir"
        PDF_OUTPUT_DIR="$prev_pdf_output_dir"
        SCRIPT_DIR="$prev_script_dir"
    )

    rm -rf "$temp_root"
}

main() {
    local cmd="${1:-sync-docs}"
    if [[ $# -gt 0 ]]; then
        shift
    fi

    if [[ -n "${1:-}" && "$cmd" == "sync-docs" && "$1" != -* ]]; then
        PDF_OUTPUT_DIR="$1"
        shift
    fi

    case "$cmd" in
        up)
            cmd_up "$@"
            ;;
        down)
            cmd_down "$@"
            ;;
        export)
            cmd_export "$@"
            ;;
        init)
            cmd_init "$@"
            ;;
        sync-docs)
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    -o|--output)
                        if [[ -z "${2:-}" ]]; then
                            echo "Output directory value is required after $1"
                            exit 1
                        fi
                        PDF_OUTPUT_DIR="$2"
                        shift 2
                        ;;
                    *)
                        echo "Unknown option $1"
                        usage
                        exit 1
                        ;;
                esac
            done
            cmd_sync_docs
            ;;
        sync-diagrams)
            if [[ $# -gt 0 ]]; then
                echo "sync-diagrams does not accept arguments"
                usage
                exit 1
            fi
            cmd_sync_diagrams
            ;;
        reload-diagrams)
            if [[ $# -gt 0 ]]; then
                echo "reload-diagrams does not accept arguments"
                usage
                exit 1
            fi
            cmd_reload_diagrams
            ;;
        render-pdf)
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    -o|--output)
                        if [[ -z "${2:-}" ]]; then
                            echo "Output directory value is required after $1"
                            exit 1
                        fi
                        PDF_OUTPUT_DIR="$2"
                        shift 2
                        ;;
                    *)
                        echo "Unknown option $1"
                        usage
                        exit 1
                        ;;
                esac
            done
            cmd_render_pdf_docs
            ;;
        check-sync)
            if [[ $# -gt 0 ]]; then
                echo "check-sync does not accept arguments"
                usage
                exit 1
            fi
            cmd_check_sync
            ;;
        self-test)
            cmd_self_test "$@"
            ;;
        -h|--help|help)
            usage
            ;;
        *)
            echo "Unknown command: $cmd"
            usage
            exit 1
            ;;
    esac
}

main "$@"

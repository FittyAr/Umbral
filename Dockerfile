# syntax=docker/dockerfile:1.7

# ────────────────────────────────────────────────────────────────────────
# Stage 0: base con pnpm
# ────────────────────────────────────────────────────────────────────────
# Astro 7 requires Node >=22.12.0. We use node:24-alpine (current Active LTS
# line) for both builder and runtime — Node 24 is the most recent LTS and
# will be supported through April 2029, giving this image the longest
# runway before another base-image bump.
FROM node:24-alpine AS base
# pnpm fijado a la misma versión que "packageManager" en package.json.
# Se instala con npm (y no con corepack) porque corepack ya no viene con
# Node 25+ y así el Dockerfile no depende de él. pnpm sólo vive en los
# stages de build: la imagen runtime no lo trae. --allow-scripts=pnpm deja
# correr el install.js de pnpm (npm 11+ bloquea scripts por defecto), que
# enlaza el binario nativo en vez del wrapper de Node.
RUN npm install -g --allow-scripts=pnpm pnpm@12.30.1 && npm cache clean --force
WORKDIR /app

# ────────────────────────────────────────────────────────────────────────
# Stage 1: build (todas las dependencias, incluidas las de desarrollo)
# ────────────────────────────────────────────────────────────────────────
FROM base AS builder

# Install deps first (cache-friendly). El store de pnpm vive en un cache
# mount de BuildKit: no queda en ninguna capa y se reutiliza entre builds.
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
RUN --mount=type=cache,id=pnpm-store,target=/pnpm/store,sharing=locked \
    pnpm install --frozen-lockfile --store-dir /pnpm/store

# Copy source and build (pnpm corre el hook prebuild → gen:icons)
COPY . .
RUN pnpm run build

# ────────────────────────────────────────────────────────────────────────
# Stage 2: node_modules de producción
# ────────────────────────────────────────────────────────────────────────
# Instalación aparte con --prod en vez de podar el node_modules del builder:
# sale un node_modules mínimo (layout de pnpm: node_modules/.pnpm + symlinks
# relativos, que COPY preserva) sin rastros de las devDependencies.
FROM base AS prod-deps
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
RUN --mount=type=cache,id=pnpm-store,target=/pnpm/store,sharing=locked \
    pnpm install --prod --frozen-lockfile --store-dir /pnpm/store

# Sharp: pnpm sólo instala los binarios @img/* que coinciden con la
# plataforma del build (os/cpu/libc), así que ya no hace falta borrar los de
# otras plataformas como con npm — y vale igual para linux/amd64 y
# linux/arm64. Verificamos que sharp cargue para fallar en el build y no en
# runtime.
RUN ls node_modules/.pnpm | grep '^@img+' \
    && node -e "import('sharp').then((s) => console.log('sharp', s.default.versions.sharp, 'libvips', s.default.versions.vips))"

# ────────────────────────────────────────────────────────────────────────
# Stage 3: runtime
# ────────────────────────────────────────────────────────────────────────
FROM node:24-alpine AS runtime
# sharp ships its own libvips via @img/sharp-libvips-*, so we don't need system vips.
# tini for proper signal handling; wget for healthcheck; git for icon packs cloning.
RUN apk add --no-cache tini wget git \
    && addgroup -S app && adduser -S app -G app

WORKDIR /app

# Copy built artifacts + production node_modules (chown in COPY = no extra layer)
COPY --from=builder --chown=app:app /app/dist ./dist
COPY --from=prod-deps --chown=app:app /app/node_modules ./node_modules
COPY --from=builder --chown=app:app /app/package.json ./package.json
# Documentation folder — mounted at runtime by src/pages/docs/*.astro via
# process.cwd()/docs. We bundle it into the image so /docs works out of the
# box without needing a host bind-mount. The folder is read-only at runtime
# (the app never writes to it), so no volume is needed.
COPY --from=builder --chown=app:app /app/docs ./docs
COPY --from=builder --chown=app:app /app/public ./public

# Pre-create writable dirs inside data volume
RUN mkdir -p /app/data/uploads /app/data/icon-packs && chown -R app:app /app/data

USER app
ENV NODE_ENV=production \
    PORT=4321 \
    HOST=0.0.0.0 \
    DATA_DIR=/app/data

EXPOSE 4321

# tini = proper signal handling + zombie reaping
ENTRYPOINT ["/sbin/tini", "--"]
CMD ["node", "./dist/server/entry.mjs"]

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD wget -q -O- http://127.0.0.1:4321/api/health || exit 1

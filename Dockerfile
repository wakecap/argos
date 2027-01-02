# syntax=docker/dockerfile:1.7
ARG TURBO_TEAM
ARG ASSETS_BASE_URL

FROM node:26-bookworm-slim AS base
ENV PNPM_HOME="/pnpm"
ENV PATH="$PNPM_HOME:$PATH"
RUN npm install -g corepack@latest --force && corepack enable

FROM base AS build
ARG TURBO_TEAM
ENV TURBO_TEAM=$TURBO_TEAM
# Origin the built frontend points at for its hashed assets. Baked in here
# because Vite resolves `base` at build time; the running container reads the
# same value from its own `ASSETS_BASE_URL` so the CSP can authorise it.
ARG ASSETS_BASE_URL
ENV ASSETS_BASE_URL=$ASSETS_BASE_URL
WORKDIR /app
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml /app
# `pnpm fetch` fails on a `patchedDependencies` entry whose file is missing.
COPY patches /app/patches
RUN pnpm fetch

COPY . /app
RUN pnpm install --offline --frozen-lockfile --config.confirmModulesPurge=false
RUN --mount=type=secret,id=TURBO_TOKEN \
  TURBO_TOKEN="$(cat /run/secrets/TURBO_TOKEN)" BUILD_MODE=production pnpm run build
RUN pnpm run clean-deps
# `infra` is the CDK app that deploys the screenshot-processing Lambdas. The
# server imports nothing from it, and aws-cdk-lib bundles its own dependencies.
RUN pnpm install --prod --filter='!@argos/infra'
# Lockfiles that a dependency ships inside its own tarball. Nothing installs from
# them, but image scanners read them and report versions the image does not have.
RUN rm -f node_modules/.pnpm/@apollo+protobufjs@*/node_modules/@apollo/protobufjs/cli/package-lock.json

# Frontend build output on its own, so CI can lift it out of the same cached
# build and upload it to the asset CDN:
#
#   docker buildx build --target dist --output type=local,dest=<dir> .
#
# CAUTION: this is the last stage, which makes it the *default* build target.
# The image build has to pass `--target build` explicitly or it will produce
# this empty scratch image instead of the app. Upstream's release workflow
# (.github/workflows/release.yml, removed from this fork) passes `target: build`.
FROM scratch AS dist
COPY --from=build /app/apps/frontend/dist /

# Default target for wakecap/actions build-image, which has no `target` input:
# the app image. Copy only the final /app: `FROM build` would keep the layers
# with the dev dependencies and the pnpm store, which `clean-deps` deletes from
# the file system but not from the image, so image scanners still report them.
FROM base AS runtime
ARG TURBO_TEAM
ARG ASSETS_BASE_URL
ENV TURBO_TEAM=$TURBO_TEAM
ENV ASSETS_BASE_URL=$ASSETS_BASE_URL
# The app runs on `node` alone. The package managers of the base image only add
# the CVEs of their own dependencies.
RUN rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack \
  /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
  /usr/local/bin/pnpm /usr/local/bin/pnpx /usr/local/bin/yarn /usr/local/bin/yarnpkg \
  /opt/yarn*
# Nothing here calls perl, and Debian 12 has no fix for its CRITICAL CVEs
# (CVE-2026-151128, CVE-2026-151129). Without it, `apt-get install` of a package
# with perl maintainer scripts fails, so install packages above this line.
RUN dpkg --purge --force-depends --force-remove-essential perl-base
WORKDIR /app
COPY --from=build /app /app

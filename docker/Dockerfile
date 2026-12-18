FROM node:22-bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends \
    git curl jq ripgrep ca-certificates python3 rsync \
    && rm -rf /var/lib/apt/lists/* \
    && npm install -g @opencode/cli
WORKDIR /workspace
CMD ["opencode"]

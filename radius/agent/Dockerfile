FROM node:22-alpine
RUN apk add --no-cache wireguard-tools
WORKDIR /app
COPY package.json ./
RUN npm install --omit=dev
COPY src ./src
USER root
CMD ["node", "src/index.mjs"]

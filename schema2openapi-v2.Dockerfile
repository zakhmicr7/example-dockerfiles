FROM node:lts-alpine

WORKDIR /app

COPY schema2openapi/ .

RUN npm install

CMD ["node", "convert.js"]
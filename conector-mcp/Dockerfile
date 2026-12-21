FROM node:22-alpine
WORKDIR /app
COPY package.json server.js ./
ENV PORT=3333
EXPOSE 3333
# Hospedado: MCP por HTTP em POST /mcp.
# Defina PAPO_CHAVE_ASSISTENTE e PAPO_MCP_TOKEN nas variáveis do host.
CMD ["node", "server.js", "--http"]

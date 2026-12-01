// Stub minimal — le bridge OpenAI fonctionne, les routes /v1/messages renverront 501.
module.exports = {
  create: async () => { throw new Error("Anthropic endpoint not installed"); },
  stream: async () => { throw new Error("Anthropic endpoint not installed"); }
};

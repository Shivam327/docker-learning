import vaultFactory from "node-vault";

const vault = vaultFactory({
  apiVersion: "v1",
  endpoint: process.env.VAULT_ADDR,
  token: process.env.VAULT_TOKEN,
});

export default async function loadSecrets() {
  const result = await vault.read("secret/data/backend");
  return result.data.data; // KV v2
}

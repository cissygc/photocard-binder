import { InteractionRequiredAuthError, PublicClientApplication } from "@azure/msal-browser";

let msal;
let scopes;

export async function initAuth(config) {
  scopes = [config.apiScope];
  msal = new PublicClientApplication({
    auth: {
      clientId: config.spaClientId,
      authority: `https://login.microsoftonline.com/${config.tenantId}`,
      redirectUri: `${window.location.origin}/`,
    },
    cache: { cacheLocation: "sessionStorage" },
  });
  await msal.initialize();
  const result = await msal.handleRedirectPromise();
  const account = result?.account ?? msal.getAllAccounts()[0];
  if (account) msal.setActiveAccount(account);
  return account;
}

export const signIn = () => msal.loginRedirect({ scopes });
export const signOut = () => msal.logoutRedirect();

export async function accessToken() {
  try {
    return (await msal.acquireTokenSilent({ scopes })).accessToken;
  } catch (error) {
    if (error instanceof InteractionRequiredAuthError) await msal.acquireTokenRedirect({ scopes });
    throw error;
  }
}

/**
 * GitHub Actions の OIDC トークンで IAM ロールを引き受ける共有手順。
 * turbo-remote-cache.mjs（書き込みロール）と framework-registry-login.mjs（レジストリの読み取りロール）が使う。
 * STS の AssumeRoleWithWebIdentity は署名の要らない Query API なので、aws CLI を使わず fetch だけで呼ぶ。
 * JWT は STS を呼ぶ前に、秘密鍵とセッショントークンは返す前に `::add-mask::` する。
 * 失敗は status だけを持つ例外にし、JWT や応答本文（stderr 相当）を含めない。
 */
export const AWS_REGION_DEFAULT = 'ap-northeast-1';
/** AWS（OIDC・STS・CodeArtifact）への fetch 1 回あたりの上限。超えたら中断し、通常の失敗と同じに扱う。 */
export const AWS_FETCH_TIMEOUT_MS = 15_000;

const xmlValue = (xml, tag) =>
  xml.match(new RegExp(`<${tag}>([^<]*)</${tag}>`))?.[1] ?? '';

/**
 * @returns {Promise<{ accessKeyId: string, secretAccessKey: string, sessionToken: string }>}
 */
export async function assumeRoleWithOidc({
  roleArn,
  sessionName,
  durationSeconds = 3600,
  region = AWS_REGION_DEFAULT,
  env = process.env,
  fetchFn = fetch,
  write = text => process.stdout.write(text),
}) {
  const url = env.ACTIONS_ID_TOKEN_REQUEST_URL;
  const bearer = env.ACTIONS_ID_TOKEN_REQUEST_TOKEN;
  if (!url || !bearer)
    throw new Error('OIDC token request env is missing (id-token: write?)');
  let res;
  try {
    res = await fetchFn(`${url}&audience=sts.amazonaws.com`, {
      headers: { Authorization: `bearer ${bearer}` },
      signal: AbortSignal.timeout(AWS_FETCH_TIMEOUT_MS),
    });
  } catch {
    throw new Error('OIDC token request failed (network)');
  }
  if (!res.ok)
    throw Object.assign(new Error('OIDC token request failed'), {
      status: res.status,
    });
  const { value: jwt } = await res.json();
  if (!jwt) throw new Error('OIDC token is empty');
  write(`::add-mask::${jwt}\n`);

  let sts;
  try {
    sts = await fetchFn(`https://sts.${region}.amazonaws.com/`, {
      method: 'POST',
      signal: AbortSignal.timeout(AWS_FETCH_TIMEOUT_MS),
      headers: {
        'content-type': 'application/x-www-form-urlencoded',
        accept: 'application/xml',
      },
      body: new URLSearchParams({
        Action: 'AssumeRoleWithWebIdentity',
        Version: '2011-06-15',
        RoleArn: roleArn,
        RoleSessionName: sessionName,
        WebIdentityToken: jwt,
        DurationSeconds: String(durationSeconds),
      }).toString(),
    });
  } catch {
    throw new Error('sts assume-role-with-web-identity failed (network)');
  }
  if (!sts.ok)
    throw Object.assign(new Error('sts assume-role-with-web-identity failed'), {
      status: sts.status,
    });
  const xml = await sts.text();
  const creds = {
    accessKeyId: xmlValue(xml, 'AccessKeyId'),
    secretAccessKey: xmlValue(xml, 'SecretAccessKey'),
    sessionToken: xmlValue(xml, 'SessionToken'),
  };
  if (Object.values(creds).some(v => !v))
    throw new Error(
      'sts assume-role-with-web-identity returned no credentials'
    );
  write(
    `::add-mask::${creds.secretAccessKey}\n::add-mask::${creds.sessionToken}\n`
  );
  return creds;
}

// Endpoint and window semantics verified against CodexBar's gemini-web provider.
const host = 'com.notchharbor.gemini_usage';
const variables = {g1Request: {entrypoints: ['GEMINI_USAGE_SETTINGS_UPGRADE_BANNER']},
                   workspaceRequest: {recommendationsForSurfaceRequests: []}};
const signature = '2/dWbCvkVB0X16r9NPnxifeOAAqdCqMf0xeWvau9yPy7g=';
let sequence = Promise.resolve();
function enqueue(fn) {
  sequence = sequence.then(fn).catch(() => status('!', '刷新失败；点击断开后可重新连接'));
}
async function status(badge, title) {
  await chrome.action.setBadgeText({text: badge});
  await chrome.action.setTitle({title});
}
async function deliver(message) {
  const reply = await chrome.runtime.sendNativeMessage(host, message);
  if (!reply?.ok) throw Error('native delivery failed');
}
async function refresh() {
  const {prefix} = await chrome.storage.local.get('prefix');
  if (typeof prefix !== 'string') return;
  const url = new URL('https://gemini.google.com' + prefix + '/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery');
  url.search = new URLSearchParams({query_signature: signature, variables: JSON.stringify(variables)});
  const response = await fetch(url, {credentials: 'include', redirect: 'error', cache: 'no-store',
                                     signal: AbortSignal.timeout(12000)});
  if (!response.ok) throw Error('usage unavailable');
  const parsed = JSON.parse((await response.text()).trim().replace(/^\)\]\}'\s*/, ''));
  const rows = Array.isArray(parsed) ? parsed : [parsed];
  const usage = rows.map(row => row?.data?.viewer?.rpcs?.getUsageInfo).find(value => Array.isArray(value?.pools));
  if (!usage) throw Error('missing usage');
  const windows = [];
  for (const [type, minutes] of [['GXU_FIVE_HOURLY', 300], ['GXU_WEEKLY', 10080]]) {
    const p = usage.pools.find(item => item?.poolType === type);
    if (Number.isFinite(p?.percentageUsed) && p.percentageUsed >= 0 && p.percentageUsed <= 1) {
      windows.push({windowMinutes: minutes, usedPercent: p.percentageUsed * 100, resetsAt: p.gxu?.windowRefreshesAt});
    }
  }
  if (!windows.length) throw Error('empty usage');
  await deliver({mode:'web', windows, pro:usage.subscriptionTier === 'TIER1'});
  await status('✓', '已同步 Gemini 网页额度；点击切回 CLI');
}
chrome.action.onClicked.addListener(tab => enqueue(async () => {
  if (typeof (await chrome.storage.local.get('prefix')).prefix === 'string') {
    await deliver({mode:'cli'});
    await chrome.storage.local.remove('prefix');
    await chrome.alarms.clear('refresh');
    return status('', '连接当前 Gemini 用量页');
  }
  const match = (tab.url || '').match(/^https:\/\/gemini\.google\.com(\/u\/\d+)?\/usage\/?(?:[?#].*)?$/);
  if (!match) {
    await chrome.tabs.create({url:'https://gemini.google.com/usage'});
    return status('', '选好 Google 账号后，再点击连接');
  }
  await deliver({mode:'web', windows:[]});
  await chrome.storage.local.set({prefix:match[1] || ''});
  await chrome.alarms.create('refresh', {periodInMinutes:5});
  await refresh();
}));
chrome.alarms.onAlarm.addListener(alarm => { if (alarm.name === 'refresh') enqueue(refresh); });
chrome.runtime.onStartup.addListener(() => enqueue(async () => {
  if (typeof (await chrome.storage.local.get('prefix')).prefix === 'string') {
    await chrome.alarms.create('refresh', {periodInMinutes:5});
    await refresh();
  }
}));

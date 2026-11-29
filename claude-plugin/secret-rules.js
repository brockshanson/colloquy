// Curated known-prefix regexes from gitleaks v8.30.1 config/gitleaks.toml.
// Copyright (c) 2018 Zachary Rice. MIT; see ./GITLEAKS-LICENSE.
// Deliberately no entropy thresholds or generic credential/assignment rules.
// One local change: the end-of-token class gitleaks uses
// for the Anthropic, OpenAI and Stripe rules also takes ordinary punctuation
// (. , : ! ? ) ] } >), so a key ending a sentence or inside brackets is
// still caught; it still refuses a match inside a longer word.
export const rules = [
  {
    "id": "anthropic-admin-api-key",
    "pattern": "\\b(sk-ant-admin01-[a-zA-Z0-9_\\-]{93}AA)(?:[\\x60'\"\\s;.,:!?)\\]}>]|\\\\[nr]|$)"
  },
  {
    "id": "anthropic-api-key",
    "pattern": "\\b(sk-ant-api03-[a-zA-Z0-9_\\-]{93}AA)(?:[\\x60'\"\\s;.,:!?)\\]}>]|\\\\[nr]|$)"
  },
  {
    "id": "github-app-token",
    "pattern": "(?:ghu|ghs)_[0-9a-zA-Z]{36}"
  },
  {
    "id": "github-fine-grained-pat",
    "pattern": "github_pat_\\w{82}"
  },
  {
    "id": "github-oauth",
    "pattern": "gho_[0-9a-zA-Z]{36}"
  },
  {
    "id": "github-pat",
    "pattern": "ghp_[0-9a-zA-Z]{36}"
  },
  {
    "id": "github-refresh-token",
    "pattern": "ghr_[0-9a-zA-Z]{36}"
  },
  {
    "id": "openai-api-key",
    "pattern": "\\b(sk-(?:proj|svcacct|admin)-(?:[A-Za-z0-9_-]{74}|[A-Za-z0-9_-]{58})T3BlbkFJ(?:[A-Za-z0-9_-]{74}|[A-Za-z0-9_-]{58})\\b|sk-[a-zA-Z0-9]{20}T3BlbkFJ[a-zA-Z0-9]{20})(?:[\\x60'\"\\s;.,:!?)\\]}>]|\\\\[nr]|$)"
  },
  {
    "id": "slack-bot-token",
    "pattern": "xoxb-[0-9]{10,13}-[0-9]{10,13}[a-zA-Z0-9-]*"
  },
  {
    "id": "slack-user-token",
    "pattern": "xox[pe](?:-[0-9]{10,13}){3}-[a-zA-Z0-9-]{28,34}"
  },
  {
    "id": "slack-webhook-url",
    "pattern": "(?:https?://)?hooks.slack.com/(?:services|workflows|triggers)/[A-Za-z0-9+/]{43,56}"
  },
  {
    "id": "stripe-access-token",
    "pattern": "\\b((?:sk|rk)_(?:test|live|prod)_[a-zA-Z0-9]{10,99})(?:[\\x60'\"\\s;.,:!?)\\]}>]|\\\\[nr]|$)"
  }
];

function firstRule(text) {
  for (const rule of rules) if (new RegExp(rule.pattern).test(text)) return rule.id;
  return null;
}

// Shell quoting can split a token ('ghp_ab'"cd"), and in a compound command
// no parsed note body rejoins it, so the text is also
// judged with its quote characters removed. Advisory: this only widens what
// a known-prefix rule can see; it adds no rule of its own.
export function secretRule(body) {
  if (typeof body !== 'string') throw new Error('body');
  const joined = body.replace(/['"]/g, '');
  return firstRule(body) || (joined !== body ? firstRule(joined) : null);
}

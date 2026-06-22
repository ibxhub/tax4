#!/usr/bin/env node
/**
 * sonar-abcd-github-issue.cjs — Create a GitHub issue for ABCD security scan failures
 * (Specialist profile) with Sonar + Wiz summaries and combined report download links.
 */

const fs = require('fs');

const MAX_GIST_FILE_CHARS = 900000;
const MAX_TABLE_ROWS = 30;

function required(name) {
  const value = process.env[name];
  if (!value) {
    throw new Error(`Missing required env var: ${name}`);
  }
  return value;
}

function log(message) {
  console.log(message);
}

function notice(message) {
  console.log(`::notice::${message}`);
}

function escCell(value) {
  return String(value ?? '')
    .replace(/\|/g, 'I')
    .replace(/\r?\n/g, ' ')
    .slice(0, 120);
}

function loadJson(path) {
  if (!fs.existsSync(path)) {
    return null;
  }
  return JSON.parse(fs.readFileSync(path, 'utf8'));
}

async function githubRequest(url, token, options = {}) {
  const response = await fetch(url, {
    ...options,
    headers: {
      Authorization: `Bearer ${token}`,
      Accept: 'application/vnd.github+json',
      'X-GitHub-Api-Version': '2022-11-28',
      'User-Agent': 'sonar-abcd-github-issue',
      'Content-Type': 'application/json',
      ...(options.headers || {}),
    },
  });

  const text = await response.text();
  let data = null;
  if (text) {
    try {
      data = JSON.parse(text);
    } catch {
      data = text;
    }
  }

  if (!response.ok) {
    const detail = typeof data === 'string' ? data : JSON.stringify(data);
    throw new Error(`GitHub API ${options.method || 'GET'} ${url} failed (${response.status}): ${detail}`);
  }

  return data;
}

async function createGistWithReports(token, runNumber, files) {
  const gistFiles = {};
  for (const [name, path] of Object.entries(files)) {
    if (!fs.existsSync(path)) {
      log(`Skipping gist file ${name} — ${path} not found`);
      continue;
    }
    const content = fs.readFileSync(path, 'utf8');
    gistFiles[name] = {
      content: content.length > MAX_GIST_FILE_CHARS
        ? `${content.slice(0, MAX_GIST_FILE_CHARS)}\n/* truncated for gist size limit */`
        : content,
    };
  }

  if (Object.keys(gistFiles).length === 0) {
    return null;
  }

  log(`Uploading ${Object.keys(gistFiles).join(', ')} to a private gist...`);
  return githubRequest('https://api.github.com/gists', token, {
    method: 'POST',
    body: JSON.stringify({
      description: `Security scan report (Sonar + Wiz) — ABCD run #${runNumber}`,
      public: false,
      files: gistFiles,
    }),
  });
}

async function postIssueComment(owner, repo, token, issueNumber, body) {
  log(`Posting report comment on issue #${issueNumber} (${body.length} chars)...`);
  return githubRequest(
    `https://api.github.com/repos/${owner}/${repo}/issues/${issueNumber}/comments`,
    token,
    {
      method: 'POST',
      body: JSON.stringify({ body }),
    },
  );
}

function buildIssuesTable(rows, columns) {
  if (!rows.length) {
    return '';
  }
  const header = `| ${columns.join(' | ')} |`;
  const divider = `| ${columns.map(() => '---').join(' | ')} |`;
  const body = rows.map((row) => `| ${columns.map((col) => escCell(row[col])).join(' | ')} |`);
  return [header, divider, ...body].join('\n');
}

function extractWizFindings(combined) {
  const wizEnvelope = combined?.wizIssues || {};
  const wizData = wizEnvelope.wizNormalised || wizEnvelope.wiz || combined?.wiz || {};
  const scan = wizEnvelope.wizCliFullOutput || wizData.scan || null;
  const rows = [];

  const pushRow = (severity, type, message, location) => {
    rows.push({ severity, type, message, location });
  };

  const result = scan?.result;
  if (result && typeof result === 'object') {
    for (const lib of result.libraries || []) {
      const pkg = lib.name || lib.path || lib.artifactName || 'library';
      for (const vuln of lib.vulnerabilities || []) {
        pushRow(
          vuln.severity || 'UNKNOWN',
          'VULNERABILITY',
          vuln.name || vuln.cve || vuln.title || vuln.description || 'Library vulnerability',
          `${pkg}${vuln.fixedVersion ? ` (fix: ${vuln.fixedVersion})` : ''}`,
        );
      }
    }

    const licenseFindings = result.licenseFindings || result.licenses || result.softwareManagement || [];
    for (const lic of licenseFindings) {
      pushRow(
        lic.severity || 'UNKNOWN',
        'LICENSE',
        lic.name || lic.license || lic.rule || lic.policyName || 'License finding',
        lic.path || lic.file || lic.package || lic.artifactName || 'N/A',
      );
    }

    for (const secret of result.secrets || []) {
      pushRow(
        secret.severity || 'HIGH',
        'SECRET',
        secret.name || secret.description || secret.rule || 'Secret finding',
        secret.path || secret.file || secret.location || 'N/A',
      );
    }
  }

  const summary = wizData.findingsSummary || null;
  const resultStatus = wizData.pipelineResult || wizData.result
    || wizEnvelope.metadata?.wizOutcome
    || combined?.wiz?.result
    || 'UNKNOWN';

  return {
    rows,
    total: rows.length || summary?.total || 0,
    result: resultStatus,
    verdict: wizData.verdict || 'N/A',
    summary,
    skipped: combined?.deploymentType === 'HTML' || resultStatus === 'SKIPPED',
  };
}

function wizFailed(wizResult, deploymentType) {
  if (deploymentType === 'html') {
    return false;
  }
  const norm = String(wizResult || '').toUpperCase();
  if (!norm || norm === 'PASSED' || norm === 'SKIPPED') {
    return false;
  }
  return norm === 'FAILED' || norm === 'UNAVAILABLE' || norm === 'PASSED_WITH_FINDINGS' || norm.includes('FAIL');
}

function buildIssueTitle({ scanBranch, runNumber, sonarTotal, wizTotal, wizResult, deploymentType }) {
  const parts = [];
  if (Number(sonarTotal) > 0) {
    parts.push(`Sonar ${sonarTotal}`);
  }
  if (wizFailed(wizResult, deploymentType) || Number(wizTotal) > 0) {
    parts.push(`Wiz ${wizTotal || wizResult}`);
  }
  const scope = parts.length ? parts.join(' + ') : 'security';
  return `[Security] Fix ${scope} on \`${scanBranch}\` — run #${runNumber}`;
}

async function main() {
  const token = required('GITHUB_TOKEN');
  const owner = required('REPO_OWNER');
  const repo = required('REPO_NAME');

  const sonarTotal = Number(process.env.TOTAL || '0');
  const bugs = process.env.BUGS || '0';
  const vulns = process.env.VULNS || '0';
  const smells = process.env.SMELLS || '0';
  const hotspots = process.env.HOTSPOTS || '0';
  const qgStatus = process.env.QG_STATUS || 'UNKNOWN';
  const qgBadge = qgStatus === 'OK' ? '✅ PASSED' : '❌ FAILED';
  const scanBranch = process.env.SCAN_BRANCH || '';
  const userProfileType = process.env.USER_PROFILE_TYPE || 'specialist';
  const appId = process.env.APP_ID || '';
  const sharepointReport = process.env.SHAREPOINT_REPORT || '';
  const sonarUrl = process.env.SONAR_URL || '';
  const projectKey = process.env.PROJECT_KEY || '';
  const runNumber = process.env.RUN_NUMBER || '';
  const runId = process.env.RUN_ID || '';
  const serverUrl = process.env.SERVER_URL || '';
  const repository = process.env.REPOSITORY || `${owner}/${repo}`;
  const outputFile = process.env.GITHUB_OUTPUT;
  const issuesTable = process.env.ISSUES_TABLE || '';
  const wizResult = process.env.WIZ_RESULT || '';
  const deploymentType = (process.env.DEPLOYMENT_TYPE || '').toLowerCase();

  const combined = loadJson('combined-security-report.json');
  const wiz = extractWizFindings(combined || {});
  const wizTableRows = wiz.rows.slice(0, MAX_TABLE_ROWS);
  const wizTable = buildIssuesTable(wizTableRows, ['severity', 'type', 'message', 'location']);

  const runUrl = `${serverUrl}/${repository}/actions/runs/${runId}`;
  const artifactsUrl = `${runUrl}#artifacts`;
  const dashboardUrl = sonarUrl && projectKey
    ? `${sonarUrl}/dashboard?id=${encodeURIComponent(projectKey)}&branch=${encodeURIComponent(scanBranch)}`
    : '';

  const hasSonar = sonarTotal > 0;
  const hasWiz = !wiz.skipped && (wizFailed(wizResult, deploymentType) || wiz.total > 0);

  log('--- ABCD security GitHub issue ---');
  log(`Repository: ${owner}/${repo}`);
  log(`Profile: ${userProfileType} | Branch: ${scanBranch}`);
  log(`Sonar issues: ${sonarTotal} | Wiz result: ${wizResult || wiz.result} | Wiz findings: ${wiz.total}`);
  log(`Files: sonar-report.json=${fs.existsSync('sonar-report.json')} combined-security-report.json=${fs.existsSync('combined-security-report.json')}`);

  if (!hasSonar && !hasWiz) {
    throw new Error('No Sonar or Wiz findings to report — issue creation should have been skipped');
  }

  const bodyParts = [
    '## 🔍 Security Scan Report (SonarQube + Wiz)',
    '',
    `> ABCD security scan — workflow run [#${runNumber}](${runUrl})`,
    '',
    '### Scan Metadata',
    '| Field | Value |',
    '|-------|-------|',
    `| User Profile   | \`${userProfileType}\` |`,
    `| Scan Branch    | \`${scanBranch}\` |`,
    appId ? `| App ID         | \`${appId}\` |` : '',
    dashboardUrl ? `| SonarQube      | [Dashboard](${dashboardUrl}) |` : '',
    sharepointReport ? `| SharePoint     | \`${sharepointReport}\` |` : '',
    `| Workflow run   | [View logs & artifacts](${artifactsUrl}) |`,
    '',
  ];

  if (hasSonar) {
    bodyParts.push(
      '### SonarQube Summary',
      '| Type | Count |',
      '|------|-------|',
      `| Quality Gate       | ${qgBadge} |`,
      `| 🐛 Bugs              | ${bugs}     |`,
      `| 🔒 Vulnerabilities   | ${vulns}    |`,
      `| 🔥 Security Hotspots | ${hotspots} |`,
      `| 💨 Code Smells       | ${smells}   |`,
      `| **Total**            | **${sonarTotal}** |`,
      '',
    );

    if (issuesTable) {
      bodyParts.push(
        `### SonarQube Issues _(first ${MAX_TABLE_ROWS} of ${sonarTotal})_`,
        '| Severity | Type | Message | Location |',
        '|----------|------|---------|----------|',
        issuesTable,
        '',
      );
    }
  } else {
    bodyParts.push('### SonarQube Summary', '', '✅ No open SonarQube issues.', '');
  }

  if (hasWiz) {
    const wizBadge = wizFailed(wizResult, deploymentType) ? '❌ FAILED' : '⚠️ FINDINGS';
    bodyParts.push(
      '### Wiz Summary',
      '| Field | Value |',
      '|-------|-------|',
      `| Result    | ${wizBadge} \`${wizResult || wiz.result}\` |`,
      `| Verdict   | \`${wiz.verdict}\` |`,
      `| Findings  | **${wiz.total}** |`,
      '',
    );

    if (wiz.summary) {
      bodyParts.push(
        '| Category | Count |',
        '|----------|-------|',
        `| Libraries | ${wiz.summary.libraries?.count ?? 0} |`,
        `| Licenses  | ${wiz.summary.licenses?.count ?? 0} |`,
        `| Secrets   | ${wiz.summary.secrets?.count ?? 0} |`,
        '',
      );
    }

    if (wizTable) {
      bodyParts.push(
        `### Wiz Issues _(first ${MAX_TABLE_ROWS} of ${wiz.total})_`,
        wizTable,
        '',
      );
    } else if (wizFailed(wizResult, deploymentType)) {
      bodyParts.push('_Wiz policy failed — see `combined-security-report.json` for full Wiz output._', '');
    }
  } else if (deploymentType === 'html') {
    bodyParts.push('### Wiz Summary', '', '_Skipped for HTML deployments (SonarQube only)._', '');
  }

  bodyParts.push(
    '---',
    '',
    '### Next steps',
    '',
    `Fix all reported issues on branch \`${scanBranch}\` and open a pull request.`,
    '',
    '- Prioritise **Sonar bugs/vulnerabilities** and **Wiz critical/high findings** first',
    '- Download the combined **JSON report** (Sonar + Wiz) from the comment below',
    dashboardUrl ? `- See [SonarQube Dashboard](${dashboardUrl}) for Sonar details` : '',
    '',
    `<!-- security:scan-branch=${scanBranch} -->`,
    `<!-- security:user-profile=${userProfileType} -->`,
    `<!-- security:app-id=${appId} -->`,
  );

  const body = bodyParts.filter(Boolean).join('\n');
  const title = buildIssueTitle({
    scanBranch,
    runNumber,
    sonarTotal,
    wizTotal: wiz.total,
    wizResult: wizResult || wiz.result,
    deploymentType,
  });

  log(`Creating GitHub issue: ${title}`);
  const issue = await githubRequest(`https://api.github.com/repos/${owner}/${repo}/issues`, token, {
    method: 'POST',
    body: JSON.stringify({
      title,
      body,
      labels: ['sonarqube', 'abcd', 'specialist'],
    }),
  });

  notice(`GitHub issue created: #${issue.number} — ${issue.html_url}`);

  let gist = null;
  try {
    gist = await createGistWithReports(token, runNumber, {
      'combined-security-report.json': 'combined-security-report.json',
      'sonar-report.json': 'sonar-report.json',
      'wiz-report.json': 'wiz-report.json',
      'sonar-report.md': 'sonar-report.md',
    });
    notice(`Security report gist created: ${gist.html_url}`);
  } catch (error) {
    log(`::warning::Could not create gist for report files: ${error.message}`);
  }

  const gistLinks = gist
    ? Object.keys(gist.files || {}).map((name) => `- [${name}](${gist.files[name].raw_url})`).join('\n')
    : '_Gist upload unavailable — use workflow artifacts instead._';

  const reportPath = fs.existsSync('combined-security-report.json')
    ? 'combined-security-report.json'
    : (fs.existsSync('sonar-report.json') ? 'sonar-report.json' : null);

  if (!reportPath) {
    throw new Error('No combined-security-report.json or sonar-report.json found — cannot attach report links');
  }

  const reportComment = [
    '## 📎 Attached security reports (Sonar + Wiz)',
    '',
    'Download separate reports from workflow artifacts or use the combined file for everything in one place.',
    '',
    '### Download',
    gistLinks,
    '',
    `[Workflow artifacts (security-report-${runNumber})](${artifactsUrl})`,
    '',
    '| File | Contents |',
    '|------|----------|',
    '| `combined-security-report.json` | Sonar + Wiz in one file |',
    '| `sonar-report.json` | SonarQube only |',
    '| `wiz-report.json` | Wiz only (`wiz` + `wizIssues`) |',
    '| `sonar-report.md` / `.html` | SonarQube human-readable (when generated) |',
  ].join('\n');

  await postIssueComment(owner, repo, token, issue.number, reportComment);
  notice(`Report download links posted on issue #${issue.number}`);

  if (outputFile) {
    fs.appendFileSync(outputFile, `number=${issue.number}\n`);
    fs.appendFileSync(outputFile, `url=${issue.html_url}\n`);
    if (gist) {
      fs.appendFileSync(outputFile, `gist_url=${gist.html_url}\n`);
    }
  }

  log('--- ABCD security GitHub issue complete ---');
}

main().catch((error) => {
  console.error(`::error::${error.message || error}`);
  process.exit(1);
});

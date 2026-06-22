#!/usr/bin/env node

const fs = require('fs');

function required(name) {
  const value = process.env[name];
  if (!value) {
    throw new Error(`Missing required env var: ${name}`);
  }
  return value;
}

async function main() {
  const token = required('GITHUB_TOKEN');
  const owner = required('REPO_OWNER');
  const repo = required('REPO_NAME');

  const total = process.env.TOTAL || '0';
  const bugs = process.env.BUGS || '0';
  const vulns = process.env.VULNS || '0';
  const smells = process.env.SMELLS || '0';
  const hotspots = process.env.HOTSPOTS || '0';
  const qgStatus = process.env.QG_STATUS || 'UNKNOWN';
  const qgBadge = qgStatus === 'OK' ? '✅ PASSED' : '❌ FAILED';
  const tempBranch = process.env.TEMP_BRANCH || '';
  const initialSha = process.env.INITIAL_SHA || '';
  const issuesTable = process.env.ISSUES_TABLE || '';
  const reportFolder = process.env.REPORT_FOLDER || '';
  const sonarUrl = process.env.SONAR_URL || '';
  const projectKey = process.env.PROJECT_KEY || '';
  const runNumber = process.env.RUN_NUMBER || '';
  const runId = process.env.RUN_ID || '';
  const serverUrl = process.env.SERVER_URL || '';
  const repository = process.env.REPOSITORY || `${owner}/${repo}`;
  const outputFile = process.env.GITHUB_OUTPUT;

  const destinations = (process.env.INPUT_DESTINATION || '')
    .split(',')
    .map((branch) => branch.trim())
    .filter(Boolean);

  const dashboardUrl = `${sonarUrl}/dashboard?id=${encodeURIComponent(projectKey)}&branch=${encodeURIComponent(tempBranch)}`;
  const runUrl = `${serverUrl}/${repository}/actions/runs/${runId}`;

  const body = [
    '## 🔍 SonarQube Scan Report',
    '',
    `> Automated scan — workflow run [#${runNumber}](${runUrl})`,
    '',
    '### Scan Metadata',
    '| Field | Value |',
    '|-------|-------|',
    `| Scan Branch     | \`${tempBranch}\` |`,
    `| Quality Gate    | ${qgBadge} |`,
    `| Target Branches | ${destinations.map((branch) => `\`${branch}\``).join(', ')} |`,
    `| Full Report     | [SonarQube Dashboard](${dashboardUrl}) |`,
    `| SharePoint      | \`${reportFolder}/\` |`,
    '',
    '### Issue Summary',
    '| Type | Count |',
    '|------|-------|',
    `| 🐛 Bugs              | ${bugs}     |`,
    `| 🔒 Vulnerabilities   | ${vulns}    |`,
    `| 🔥 Security Hotspots | ${hotspots} |`,
    `| 💨 Code Smells       | ${smells}   |`,
    `| **Total**            | **${total}** |`,
    '',
    `### Top Issues _(first 30 of ${total})_`,
    '| Severity | Type | Message | Location |',
    '|----------|------|---------|----------|',
    issuesTable,
    '',
    '---',
    '',
    '## 🤖 Copilot — Instructions',
    '',
    `**Fix all SonarQube issues listed above, then open a pull request targeting \`${tempBranch}\`.**`,
    '',
    `1. Create a branch from \`${tempBranch}\` and commit your fixes`,
    `2. Open a pull request targeting \`${tempBranch}\``,
    '3. Once all fixes are committed and the PR is ready, **add a comment on the PR with exactly:**',
    '',
    '```',
    'issue fixed and ready for merge',
    '```',
    '',
    '- Prioritise **Bugs** and **Vulnerabilities** first',
    `- See [SonarQube Dashboard](${dashboardUrl}) for full details`,
    '',
    'Once merged, the pipeline will propagate your fixes to:',
    destinations.map((branch) => `- \`${branch}\``).join('\n'),
    '',
    `<!-- sonar:temp-branch=${tempBranch} -->`,
    `<!-- sonar:initial-sha=${initialSha} -->`,
    `<!-- sonar:destinations=${destinations.join(',')} -->`,
    `<!-- sonar:report-folder=${reportFolder} -->`,
  ].join('\n');

  const response = await fetch(`https://api.github.com/repos/${owner}/${repo}/issues`, {
    method: 'POST',
    headers: {
      Authorization: `Bearer ${token}`,
      Accept: 'application/vnd.github+json',
      'X-GitHub-Api-Version': '2022-11-28',
      'User-Agent': 'sonar-create-issue-script',
      'Content-Type': 'application/json',
    },
    body: JSON.stringify({
      title: `[SonarQube] Fix ${total} issue(s) on \`${tempBranch}\` — run #${runNumber}`,
      body,
      labels: ['sonarqube', 'copilot'],
    }),
  });

  if (!response.ok) {
    const details = await response.text();
    throw new Error(`GitHub issue create failed (${response.status}): ${details}`);
  }

  const issue = await response.json();
  if (outputFile) {
    fs.appendFileSync(outputFile, `number=${issue.number}\n`);
    fs.appendFileSync(outputFile, `url=${issue.html_url}\n`);
  }

  console.log(`Issue created: ${issue.html_url}`);
}

main().catch((error) => {
  console.error(error.message || error);
  process.exit(1);
});
# PHP dependency check

A GitHub Action that tells you, on a schedule, when a PHP application needs dependency work:

- **Security support.** When the PHP version and the Laravel major version it runs on stop getting security fixes, using the dates published on [endoflife.date](https://endoflife.date).
- **Known vulnerabilities.** Security advisories against the packages in `composer.lock`, from `composer audit`. Advisories in packages you ship are kept apart from ones in dev-only packages.
- **Abandoned packages.** Packages their maintainers have marked as abandoned.

It writes the report to the job summary and, if you give it a Slack token, posts it to a channel. It reports on every run, including when nothing needs action, so a missing report stands out.

```text
acme/shop 🚨 Monthly dependency check: something needs action.
✅ PHP 8.4: security support until 2028-12-31 (761 days).
🚨 Laravel 10.48.29: security support ended on 2025-02-04, 665 days ago.
🚨 composer audit: 3 security advisories, 2 in production packages:
    • guzzlehttp/psr7 1.8.0: CVE-2022-24775, CVE-2023-29197
    • twig/twig v3.0.0 (dev only): CVE-2024-45411
ℹ️ Ignored advisories (accepted in composer.json): 1
    • twig/twig: CVE-2022-23614 (only renders our own templates)
⚠️ Abandoned packages: doctrine/annotations.
Warning window: 180 days. Support dates from endoflife.date. View the run
```

## How findings are ranked

The report's first line takes the level of its most severe finding.

| Level | When |
| --- | --- |
| 🚨 alert | PHP or Laravel is out of security support, or an advisory affects a package in `packages` (one that ships). |
| ⚠️ warning | Security support ends within `warn-days`; advisories affect only `packages-dev`; a package is abandoned; or a version or repository could not be checked. |
| ℹ️ info | Nothing needs action. |

Advisories you ignore in `composer.json` (`config.audit.ignore`) do not raise the level, but they are listed on every run, with the reason you gave, so the decision gets revisited.

## Usage

Run it once a month and post to Slack:

```yaml
name: Dependency check

on:
  schedule:
    - cron: '0 13 1 * *'   # 13:00 UTC on the 1st of every month
  workflow_dispatch:

permissions:
  contents: read

jobs:
  check:
    runs-on: ubuntu-latest
    timeout-minutes: 10
    steps:
      - uses: actions/checkout@v7
        with:
          persist-credentials: false
      - uses: AdAction/php-dependency-check@v1
        with:
          title: Monthly dependency check
          slack-token: ${{ secrets.SLACK_TOKEN }}
          slack-channel: C0123456789   # the channel ID, not its name
```

Without `slack-token` the report only goes to the job summary and the `report` output, so you can send it anywhere else, or fail the job on `level`:

```yaml
      - uses: AdAction/php-dependency-check@v1
        id: deps
      - if: steps.deps.outputs.level == 'alert'
        run: exit 1
```

### Trying it from a pull request

To see the report before the first scheduled run, also run the workflow on pull requests that change it, and post to Slack only when the pull request gets a label. The post is marked as a test run.

```yaml
on:
  schedule:
    - cron: '0 13 1 * *'
  workflow_dispatch:
  pull_request:
    types: [opened, synchronize, reopened, labeled]
    paths:
      - .github/workflows/dependency-check.yml

jobs:
  check:
    runs-on: ubuntu-latest
    timeout-minutes: 10
    steps:
      - uses: actions/checkout@v7
        with:
          persist-credentials: false
      - uses: AdAction/php-dependency-check@v1
        with:
          title: Monthly dependency check
          # On pull requests, post only when the `test-slack-post` label is added.
          slack-token: ${{ (github.event_name != 'pull_request' || github.event.label.name == 'test-slack-post') && secrets.SLACK_TOKEN || '' }}
          slack-channel: C0123456789
          test-run-url: ${{ github.event.pull_request.html_url }}
```

### Slack setup

Create a Slack app with the `chat:write` bot scope, install it in your workspace, invite it to the channel, and store its bot token (`xoxb-…`) as a repository or organization secret.

## Inputs

| Input | Default | Description |
| --- | --- | --- |
| `working-directory` | `.` | Directory that holds `composer.json` and `composer.lock`. |
| `warn-days` | `180` | Warn when security support ends within this many days. |
| `title` | `Dependency check` | Name of the report, shown in its first line. |
| `php-version` | `8.4` | PHP version used to run Composer. It does not need to match your application's. |
| `setup-php` | `true` | Set to `false` when PHP and Composer are already on the runner. |
| `composer-auth` | | `COMPOSER_AUTH` JSON. Only needed for a private Composer-type repository (see below). |
| `slack-token` | | Slack bot token with `chat:write`. When empty, nothing is posted. |
| `slack-channel` | | Slack channel ID. Required with `slack-token`. |
| `test-run-url` | | Marks the report as a test run and links to this URL. |

## Outputs

| Output | Description |
| --- | --- |
| `level` | `info`, `warning` or `alert`. |
| `report` | The report, as Slack mrkdwn text. |

## What it checks, exactly

- **PHP:** the lowest version your `require.php` constraint allows (`^8.2 || ^8.3` is checked as 8.2), since that is the oldest version the application claims to run on.
- **Laravel:** the `laravel/framework` version in `composer.lock`, by major version (by minor for 5.x). Skipped when the application does not use Laravel.
- **Advisories:** `composer audit --locked`, which reads `composer.lock` and installs nothing. Advisories come from Packagist and from any Composer-type repository in `composer.json`. VCS repositories are not queried, so private packages from Git need no credentials; a private Composer-type repository (for example Private Packagist) needs `composer-auth`.

It needs a committed `composer.lock`, so it suits applications, not libraries.

## License

[MIT](LICENSE)

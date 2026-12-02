// Exercise exit policy with synthetic data; never measures wall clock or starts UI.
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
const directory = mkdtempSync(join(tmpdir(), 'inkora-perf-compare-'));
try {
  const baseline = join(directory, 'baseline.fixture');
  writeFileSync(baseline, JSON.stringify({ metrics: {
    'editor.parse/large': { unit: 'ms', value: 10, profiles: ['light'] },
    'launch.launch/warm': { unit: 'ms', value: 100, profiles: ['full'] },
  }, threshold: { relative: 0.2 } }));
  const run = (metric, strict, profile = 'light') => {
    writeFileSync(join(directory, 'editor.json'), JSON.stringify({ layer: 'editor', profile, metrics: metric }));
    return spawnSync(process.execPath, ['scripts/perf/compare-baseline.mjs', '--baseline', baseline,
      '--results-dir', directory, ...(strict ? ['--fail'] : [])], {
      encoding: 'utf8', env: { ...process.env, INKORA_PERF_STRICT: '0' },
    });
  };
  const metric = (value, unit = 'ms') => ({ 'parse/large': { unit, value } });
  assert.equal(run(metric(12), true).status, 0);
  assert.match(run(metric(13), false).stdout, /REGRESSION/);
  assert.equal(run(metric(13), false).status, 0);
  assert.equal(run(metric(13), true).status, 1);
  assert.equal(run({}, true).status, 1);
  assert.equal(run(metric(10, 'MB'), true).status, 1);
  assert.equal(run(metric(null), true).status, 1);
  assert.equal(run(metric(10), true, 'full').status, 1);
  const launch = join(directory, 'launch.fixture');
  writeFileSync(launch, JSON.stringify({ metrics: {
    'launch/first': { unit: 'ms', value: 500 }, 'launch/warm': { unit: 'ms', value: 400 },
  } }));
  writeFileSync(join(directory, 'manifest.json'), JSON.stringify([{ attachments: [{
    suggestedHumanReadableName: 'inkora-launch.json', exportedFileName: 'launch.fixture',
  }] }]));
  const metricResults = [{ testIdentifier: 'PerformanceBaselineUITests/testApplicationMemoryMetric()',
    testRuns: [{ metrics: [{ identifier: 'com.apple.dt.XCTMetric_Memory-com.huruizhi.Darter.physical_peak',
      unitOfMeasurement: 'kB', measurements: [100000, 120000, 110000] }] }] }];
  const stub = join(directory, 'xcrun');
  const writeMetrics = (results) => writeFileSync(stub, '#!/usr/bin/env node\nprocess.stdout.write(' +
    JSON.stringify(JSON.stringify(results)) + ');\n', { mode: 0o755 });
  const extract = (...args) => spawnSync(process.execPath, ['scripts/perf/extract-launch-memory.mjs',
    'unused.xcresult', launch, directory, ...args], { encoding: 'utf8', env: { ...process.env, PATH: directory + ':' + process.env.PATH } });
  writeMetrics(metricResults);
  assert.equal(extract().status, 0);
  assert.equal(JSON.parse(readFileSync(launch, 'utf8')).metrics['launch/peak-physical-memory'].value, 110);
  const uiBundleIdentifier = 'com.huruizhi.Darter.UITesting';
  metricResults[0].testRuns[0].metrics[0].identifier = `com.apple.dt.XCTMetric_Memory-${uiBundleIdentifier}.physical_peak`;
  writeMetrics(metricResults);
  assert.equal(extract(uiBundleIdentifier).status, 0);
  assert.equal(JSON.parse(readFileSync(launch, 'utf8')).metrics['launch/peak-physical-memory'].value, 110);
  assert.notEqual(extract().status, 0);
  writeMetrics([]);
  assert.notEqual(extract().status, 0);
  console.log('Launch memory extraction: bundle identifier, median, unit conversion and missing metric checks passed.');
  console.log('Performance comparison: threshold, warn/strict, missing, invalid and profile checks passed.');
} finally {
  rmSync(directory, { recursive: true, force: true });
}

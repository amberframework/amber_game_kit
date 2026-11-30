// A tiny in-browser spec runner: describe / it / expect, async tests, one
// result per test. web/spec/index.html runs it; tooling/web_spec.rb reads
// window.specResults through headless Chrome.

const listOfTests = [];
const stackOfNames = [];
export const TEST_TIMEOUT_MS = 5000;

export function describe(name, body) {
  stackOfNames.push(name);
  try { body(); } finally { stackOfNames.pop(); }
}

export function it(name, body) {
  listOfTests.push({ name: [...stackOfNames, name].join(" "), body });
}

function show(value) {
  try { return JSON.stringify(value); } catch { return String(value); }
}

function deepEqual(a, b) {
  if (Object.is(a, b)) return true;
  if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
  if (Array.isArray(a) !== Array.isArray(b)) return false;
  const keysA = Object.keys(a);
  const keysB = Object.keys(b);
  if (keysA.length !== keysB.length) return false;
  return keysA.every((key) => Object.prototype.hasOwnProperty.call(b, key) && deepEqual(a[key], b[key]));
}

export function expect(actual) {
  const fail = (message) => { throw new Error(message); };
  return {
    toBe(expected) { if (!Object.is(actual, expected)) fail(`expected ${show(actual)} to be ${show(expected)}`); },
    toEqual(expected) { if (!deepEqual(actual, expected)) fail(`expected ${show(actual)} to equal ${show(expected)}`); },
    toBeCloseTo(expected, tolerance = 1e-6) { if (!(Math.abs(actual - expected) <= tolerance)) fail(`expected ${show(actual)} to be within ${tolerance} of ${show(expected)}`); },
    toBeTruthy() { if (!actual) fail(`expected ${show(actual)} to be truthy`); },
    toBeFalsy() { if (actual) fail(`expected ${show(actual)} to be falsy`); },
    toBeNull() { if (actual !== null) fail(`expected ${show(actual)} to be null`); },
    toBeGreaterThan(expected) { if (!(actual > expected)) fail(`expected ${show(actual)} to be greater than ${show(expected)}`); },
    toBeLessThan(expected) { if (!(actual < expected)) fail(`expected ${show(actual)} to be less than ${show(expected)}`); },
    toContain(expected) { if (!actual.includes(expected)) fail(`expected ${show(actual)} to contain ${show(expected)}`); },
    toThrow(pattern) {
      try { actual(); } catch (error) {
        if (pattern && !pattern.test(String(error.message))) fail(`expected the error ${show(error.message)} to match ${pattern}`);
        return;
      }
      fail("expected the function to throw");
    },
  };
}

export function wait(ms) { return new Promise((resolve) => setTimeout(resolve, ms)); }

export async function runAll(onResult = () => {}) {
  const listOfResults = [];
  for (const test of listOfTests) {
    const startedAt = performance.now();
    let error = null;
    try {
      await Promise.race([
        Promise.resolve().then(() => test.body()),
        wait(TEST_TIMEOUT_MS).then(() => { throw new Error(`timed out after ${TEST_TIMEOUT_MS} ms`); }),
      ]);
    } catch (caught) {
      error = caught && caught.stack ? String(caught.stack).split("\n").slice(0, 3).join(" | ") : String(caught);
    }
    const result = { name: test.name, isPassed: error === null, error, ms: Math.round(performance.now() - startedAt) };
    listOfResults.push(result);
    onResult(result);
  }
  return listOfResults;
}

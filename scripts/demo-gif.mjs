// Records the README's GIF: two people in two browsers bid against each other, and
// each sees every change live. Holdfast's page, driven the way Holdfast's own bid-war
// test drives it (vendor/holdfast/e2e/bid-war.spec.ts), frames joined side by side.
//
//   scripts/demo-gif.sh            starts a node and the fake, then runs this
//
// The tools are not dependencies of the project. Install them once, with the
// Chromium that Playwright downloads (about 100 MB, into its own cache):
//
//   npm i --prefix tmp/demo-gif playwright-core@1.65.2 gifenc@1.0.3 pngjs@7.0.0
//   npx --prefix tmp/demo-gif playwright-core install chromium
//
// Environment: BASE (default http://localhost:3000), AUCTION (the id to bid on),
// OUT (default docs/img/demo.gif), FRAMES (a directory to also write each frame to
// as a PNG, to look at).
import { createRequire } from 'node:module';
import { mkdirSync, writeFileSync } from 'node:fs';

const require = createRequire(new URL('../tmp/demo-gif/', import.meta.url));
const { chromium } = require('playwright-core');
const { GIFEncoder, quantize, applyPalette } = require('gifenc');
const { PNG } = require('pngjs');

const BASE = process.env.BASE ?? 'http://localhost:3000';
const AUCTION = process.env.AUCTION;
const OUT = process.env.OUT ?? 'docs/img/demo.gif';
if (!AUCTION) throw new Error('set AUCTION to the auction id');

const WIDTH = 480;
const HEIGHT = 660;
const GAP = 8;

const browser = await chromium.launch();
const sizes = { viewport: { width: WIDTH, height: HEIGHT }, deviceScaleFactor: 1 };

async function bidder(name) {
  const page = await (await browser.newContext(sizes)).newPage();
  await page.goto(`${BASE}/auctions/${AUCTION}`);
  await page.getByLabel('Dev sign-in name').fill(name);
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
  try {
    await page.getByText(`Signed in as ${name}`).waitFor({ timeout: 10_000 });
  } catch (error) {
    console.error(`${name} did not sign in. The page says:\n${await page.locator('body').innerText()}`);
    throw error;
  }
  await page.getByText('Live', { exact: true }).waitFor();
  return page;
}

const alice = await bidder('alice');
const bob = await bidder('bob');

const gif = GIFEncoder();
let count = 0;
if (process.env.FRAMES) mkdirSync(process.env.FRAMES, { recursive: true });
async function frame(delay) {
  const [a, b] = await Promise.all([alice.screenshot(), bob.screenshot()]);
  const left = PNG.sync.read(a);
  const right = PNG.sync.read(b);
  const width = WIDTH * 2 + GAP;
  const rgba = new Uint8Array(width * HEIGHT * 4).fill(255);
  for (let y = 0; y < HEIGHT; y++) {
    rgba.set(left.data.subarray(y * WIDTH * 4, (y + 1) * WIDTH * 4), y * width * 4);
    rgba.set(right.data.subarray(y * WIDTH * 4, (y + 1) * WIDTH * 4), (y * width + WIDTH + GAP) * 4);
  }
  if (process.env.FRAMES) {
    const png = new PNG({ width, height: HEIGHT });
    png.data = Buffer.from(rgba);
    writeFileSync(`${process.env.FRAMES}/frame-${++count}.png`, PNG.sync.write(png));
  }
  const palette = quantize(rgba, 256);
  gif.writeFrame(applyPalette(rgba, palette), width, HEIGHT, { palette, delay });
}

async function bid(page, dollars) {
  await page.getByLabel(/Your bid in dollars/).fill(dollars);
  await page.getByRole('button', { name: 'Bid', exact: true }).click();
}

await frame(1500);

// Alice opens; Bob's page follows without a reload.
await bid(alice, '10.00');
await alice.getByTestId('bid-status').getByText('Your bid is the high bid.').waitFor();
await bob.getByTestId('current-price').getByText('$10.00').waitFor();
await frame(2200);

// Bob outbids; Alice sees that she has been outbid.
await bid(bob, '12.00');
await bob.getByTestId('bid-status').getByText('Your bid is the high bid.').waitFor();
await alice.getByTestId('bid-status').getByText('You’ve been outbid.').waitFor();
await frame(2200);

// A bid under the minimum is refused, in words.
await bid(alice, '12.50');
await alice.getByTestId('bid-status').getByText('Not accepted: the bid is below the minimum.').waitFor();
await frame(2200);

// The auction closes on the server's clock, and both pages show the sale.
await bob.getByTestId('result').getByText('You won, at $12.00.').waitFor({ timeout: 60_000 });
await alice.getByTestId('result').waitFor();
await frame(3500);

gif.finish();
writeFileSync(OUT, gif.bytes());
await browser.close();
console.log(`wrote ${OUT}, ${(gif.bytes().length / 1024).toFixed(0)} KB`);

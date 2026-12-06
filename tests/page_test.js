// Data Move page logic: the source tree's tick state, what is sent, and what the preview counts.
// Runs the real functions out of DataMove.page (node, state, setSel, picked, units) against small trees.
// Usage: node tests/page_test.js      (run by tests/syntax.sh)
const fs = require('fs'), assert = require('assert'), path = require('path');
const src = fs.readFileSync(path.join(__dirname, '..', 'source/usr/local/emhttp/plugins/rebalance/DataMove.page'), 'utf8');
const a = src.indexOf('  function node('), b = src.indexOf('  function loaded(');
assert(a > 0 && b > a, 'DataMove.page: the tree functions moved - update the markers in tests/page_test.js');
const make = new Function('D', 'var TREE = null; function depth() { return D; }\n' + src.slice(a, b) +
  '\nreturn { node: node, state: state, setSel: setSel, picked: picked, units: units, set: function (t) { TREE = t; } };');

let fails = 0;
function check(name, fn) { try { fn(); console.log('  ok    ' + name); } catch (e) { fails++; console.log('  FAIL  ' + name + '\n        ' + e.message.split('\n')[0]); } }

const BAD = 'name is not valid UTF-8 - tick its folder to move it';
// disk1 > movies (share, depth 1) > kids, beside an untouched music share; each kid is [name, kind, excluded, why]
function tree(D, kids) {
  const P = make(D), disk = P.node('disk1', '', 'disk1', 'disk', 0, 0, false, false), share = P.node('disk1', 'movies', 'movies', 'dir', 0, 1, false, false);
  share.kids = kids.map(k => P.node('disk1', 'movies/' + k[0], k[0], k[1], 10, 2, false, !!k[2], k[3]));
  disk.kids = [share, P.node('disk1', 'music', 'music', 'dir', 0, 1, false, false)]; P.set([disk]);   // a second share, so ticking one is not the whole disk
  return { P, disk, share };
}
const names = P => P.units().map(u => u.n.name).sort();

console.log('== Data Move page: tick state and preview');
check('a ticked share with a normal and a bad-name entry is fully ticked and sent whole', () => {
  const { P, share } = tree(1, [['Movie', 'dir'], ['Bad�Name', 'file', true, BAD]]);
  P.setSel(share, true);
  assert.strictEqual(P.state(share), 'all');
  assert.deepStrictEqual(P.picked().map(n => n.rel), ['movies']);
});
check('the preview counts a bad-name entry the engine will move', () => {
  const { P, share } = tree(1, [['Movie', 'dir'], ['Bad�Name', 'file', true, BAD]]);
  P.setSel(share, true);
  assert.deepStrictEqual(names(P), ['Bad�Name', 'Movie']);
});
check('a ticked folder whose only children are bad names stays ticked and is sent', () => {
  const { P, share } = tree(1, [['Bad�Name', 'file', true, BAD]]);
  P.setSel(share, true);
  assert.strictEqual(P.state(share), 'all');
  assert.deepStrictEqual(P.picked().map(n => n.rel), ['movies']);
});
check('a bad-name entry cannot be ticked on its own', () => {
  const { P, share } = tree(1, [['Movie', 'dir'], ['Bad�Name', 'file', true, BAD]]);
  P.setSel(share.kids[1], true);
  assert.strictEqual(share.kids[1].sel, false);
  assert.strictEqual(P.state(share), 'none');
  assert.deepStrictEqual(P.picked(), []);
});
check('a folder whose children are all excluded in settings is nothing to move', () => {
  const { P, share } = tree(1, [['isos', 'dir', true], ['more', 'dir', true]]);
  P.setSel(share, true);
  assert.strictEqual(P.state(share), 'none');
  assert.deepStrictEqual(P.picked(), []);
});
check('a normal entry unticked beside a bad-name entry leaves the share unticked', () => {
  const { P, share } = tree(1, [['Movie', 'dir'], ['Other', 'dir'], ['Bad�Name', 'file', true, BAD]]);
  P.setSel(share.kids[0], true);
  assert.strictEqual(P.state(share), 'some');
  assert.deepStrictEqual(P.picked().map(n => n.rel), ['movies/Movie']);
});

if (fails) { console.log(fails + ' check(s) failed'); process.exit(1); }
console.log('page checks passed');

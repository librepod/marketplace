import { test } from 'node:test';
import assert from 'node:assert/strict';
import { superpowersRun, isStop, verdict, prUrl, type Band, type Io } from '../superpowers-run.ts';

const URL = 'https://github.com/o/r/pull/7';

// A fake Io: scripted review verdicts and human replies; records every step, prompt and question.
function fake(verdicts: string[], replies: string[] = []) {
  const calls: string[] = [], prompts: Record<string, string> = {}, questions: string[] = [];
  const io: Io = {
    async step(stage: string, prompt: string, band: Band) {
      calls.push(`${stage} ${band}`);
      prompts[stage] = prompt;
      if (stage === 'design') return `opened the PR\n${URL}`;
      if (stage.startsWith('review-')) return `findings posted\nVerdict: ${verdicts.shift()}`;
      return 'ok';
    },
    async ask(q: string) { questions.push(q); return replies.shift()!; },
  };
  return { io, calls, prompts, questions };
}

const start = ['design design', 'plan design', 'build implement'];

test('ready on first review', async () => {
  const f = fake(['ready']);
  assert.deepEqual(await superpowersRun(f.io, 'k3x9qa', 12), { outcome: 'ready', url: URL });
  assert.deepEqual(f.calls, [...start, 'review-1 review']);
  assert.deepEqual(f.questions, []);
});

test('two fixes then ready', async () => {
  const f = fake(['changes', 'changes', 'ready']);
  assert.equal((await superpowersRun(f.io, 'k3x9qa', 12)).outcome, 'ready');
  assert.deepEqual(f.calls, [...start, 'review-1 review', 'fix-1 fix', 'review-2 review', 'fix-2 fix', 'review-3 review']);
  assert.deepEqual(f.questions, []);
});

test('escalates after 2 fix rounds, stop ends', async () => {
  const f = fake(['changes', 'changes', 'changes'], [' STOP ']);
  assert.deepEqual(await superpowersRun(f.io, 'k3x9qa', 12), { outcome: 'stopped', url: URL });
  assert.deepEqual(f.questions, [`Review still has Critical or Important findings after 2 fix rounds: ${URL}. Reply with guidance for another fix round, or "stop".`]);
  assert.ok(!f.calls.includes('fix-3 fix'));
});

test('guidance gets a third fix carrying the reply, then asks again', async () => {
  const f = fake(['changes', 'changes', 'changes', 'changes'], ['use the existing helper', 'stop']);
  assert.equal((await superpowersRun(f.io, 'k3x9qa', 12)).outcome, 'stopped');
  assert.match(f.prompts['fix-3'], /use the existing helper/);
  assert.doesNotMatch(f.prompts['fix-1'], /use the existing helper/);
  assert.doesNotMatch(f.prompts['fix-2'], /use the existing helper/);
  assert.equal(f.questions.length, 2);
  assert.ok(f.calls.includes('review-4 review'));
});

test('isStop', () => {
  assert.equal(isStop('stop'), true);
  assert.equal(isStop(' Stop\n'), true);
  assert.equal(isStop('Stop.'), true);
  assert.equal(isStop('stop!'), true);
  assert.equal(isStop('stop doing X and do Y'), false);
  assert.equal(isStop(''), false);
});

test('verdict', () => {
  assert.equal(verdict('x\n**Verdict: ready** · https://github.com/o/r/pull/7\n\n'), 'ready');
  assert.equal(verdict('Verdict: changes'), 'changes');
  assert.throws(() => verdict('looks good'), /no Verdict line/);
});

test('verdict tolerates _emphasis_ and a trailing line after it', () => {
  assert.equal(verdict('x\n_Verdict: ready_'), 'ready');
  assert.equal(verdict('Verdict: changes\nComment: https://github.com/o/r/pull/7#issuecomment-1'), 'changes');
});

test('prUrl', () => {
  assert.equal(prUrl('https://github.com/o/r/pull/1 then https://github.com/o/r/pull/2.'), 'https://github.com/o/r/pull/2');
  assert.throws(() => prUrl('no link'), /no PR URL/);
});

"""Compare Agent history latency with a Git revision, using only generated logs.

Run with python3 scripts/benchmark-agent-history.py [baseline-revision].
"""
import json
from pathlib import Path
import statistics
import subprocess
import sys
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
SOURCE = Path('boringNotch/components/Notch/AgentConversationHistory.swift')
SESSION = '12345678-1234-4567-8912-0123456789ab'
DRIVER = r'''
import Foundation

@main struct Measure {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let file = URL(fileURLWithPath: CommandLine.arguments[2])
        let id = UUID(uuidString: CommandLine.arguments[3])!
        let bookmark = try root.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        for sample in 0..<5 {
            let start = DispatchTime.now().uptimeNanoseconds
            let page: AgentConversationPage
            if sample < 2 {
                page = try AgentConversationHistory.page(file: file, source: .codex, before: nil)
            } else {
                page = try AgentConversationHistory.read(bookmark: bookmark, source: .codex, id: id,
                    before: nil, knownFile: sample == 4 ? nil : file, limit: 10).page
            }
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            precondition(page.messages.count == (sample < 2 ? 6 : 10))
            let fingerprint = page.messages.map { "\($0.id)/\($0.role)/\($0.text)" }.joined(separator: "|")
            print(elapsed, page.before!, fingerprint)
        }
    }
}
'''

def fixture(root):
    path = root / f'rollout-bench-{SESSION}.jsonl'
    with path.open('w') as stream:
        print(json.dumps({'type': 'session_meta', 'payload': {'id': SESSION}}), file=stream)
        for i in range(20_000):
            if i % 4 == 1:
                row = {'type': 'response_item', 'payload': {'type': 'function_call_output', 'output': 'x' * 160}}
            else:
                role = 'user_message' if i % 4 == 0 else 'agent_message'
                row = {'type': 'event_msg', 'payload': {'type': role, 'message': f'message-{i}'}}
            print(json.dumps(row), file=stream)
    for i in range(500):
        folder = root / str(i % 16)
        folder.mkdir(exist_ok=True)
        (folder / f'rollout-{i}.jsonl').touch()
    return path


def benchmark(tmp, baseline):
    original = tmp / 'Original.swift'
    original.write_bytes(subprocess.check_output(['git', 'show', f'{baseline}:{SOURCE}'], cwd=ROOT))
    candidate = tmp / 'Candidate.swift'
    candidate.write_bytes((ROOT / SOURCE).read_bytes())
    driver = tmp / 'Measure.swift'
    driver.write_text(DRIVER)
    builds = [tmp / 'baseline', tmp / 'candidate']
    for src, binary in zip([original, candidate], builds):
        subprocess.run(['xcrun', 'swiftc', '-O', '-parse-as-library', src, driver, '-o', binary], check=True)
    logs = tmp / 'threads'
    logs.mkdir()
    file = fixture(logs)
    names = ('Preview parser, first', 'Preview parser, repeat', 'Detail read, known path, first',
             'Detail read, known path, repeat', 'Detail read, locate file and read')
    timings = {b: [[] for _ in names] for b in builds}
    expected = None
    for i in range(16):
        for binary in (builds if i % 2 == 0 else reversed(builds)):
            out = subprocess.check_output([binary, logs, file, SESSION], text=True)
            rows = [line.split(' ', 1) for line in out.splitlines()]
            assert len(rows) == len(names)
            fingerprints = [row[1] for row in rows]
            assert fingerprints[0] == fingerprints[1]
            assert fingerprints[2] == fingerprints[3] == fingerprints[4]
            if expected is None:
                expected = fingerprints
            assert fingerprints == expected, 'Message IDs, roles, text or cursor differ'
            if i:  # First pair warms the filesystem cache.
                for samples, (elapsed, _) in zip(timings[binary], rows):
                    samples.append(int(elapsed) / 1e6)
    for col, name in enumerate(names):
        old, new = (statistics.median(timings[b][col]) for b in builds)
        print(f'{name}: {old:.3f} → {new:.3f} ms ({old / new:.1f}×, 15 paired samples)')


if __name__ == '__main__':
    with TemporaryDirectory(prefix='notch-harbor-bench-') as work:
        benchmark(Path(work), sys.argv[1] if len(sys.argv) > 1 else 'v2.15.1')

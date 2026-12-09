#!/usr/bin/env python3
"""Validate the acceptance artifacts with no third-party dependencies."""
import json
import pathlib
import struct
import subprocess
import sys

root = pathlib.Path(__file__).resolve().parents[2]
artifacts = root / 'tests/reports/artifacts'
reports = root / 'tests/reports/second_round'
binary = root / '.build/release/吉他谱视频提取器'
truth = root / 'tests/fixtures/second_round'
expected = {
    'score-horizontal': (2010, 540, True),
    'score-playhead': (2010, 540, True),
    'score-vertical-continuous': (960, 1440, True),
    'score-page-jump': (1408, 540, False),
    'score-vertical': (960, 736, False),
}
items = []
for name, (width, height, complete) in expected.items():
    image = artifacts / f'{name}-result.png'
    pdf = artifacts / f'{name}-result.pdf'
    project = artifacts / f'{name}-result.json'
    with image.open('rb') as f:
        header = f.read(24)
    got_width, got_height = struct.unpack('>II', header[16:24]) if header.startswith(b'\x89PNG\r\n\x1a\n') else (0, 0)
    doc = json.loads(project.read_text())
    pdf_info = subprocess.run(['pdfinfo', str(pdf)], capture_output=True, text=True)
    pages = int(next((line.split(':', 1)[1].strip() for line in pdf_info.stdout.splitlines() if line.startswith('Pages:')), '0'))
    timeline = doc['时间轴映射']
    source = pathlib.Path(doc['视频素材'])
    good = (got_width, got_height) == (width, height) and doc['拼接完整'] == complete and pages > 0 and source.exists()
    good &= len(timeline) > 0 and all('拼接图X' in item and '拼接图Y' in item and '区域宽' in item and '视频结束秒' in item for item in timeline)
    good &= doc['视频时间类型'] == '本地视频解码时间戳'
    if complete:
        good &= abs(timeline[-1]['视频结束秒'] - 7.2) < 0.11
        good &= timeline[-1]['拼接图X' if width > height else '拼接图Y'] == (1050 if width > height else 900)
    else:
        good &= bool(doc['待检查']) and len(timeline) < doc['采样帧数']
    items.append({'name': name, 'status': 'PASS' if good else 'FAIL', 'png': [got_width, got_height],
                  'pdfPages': pages, 'timelineEntries': len(timeline), 'complete': doc['拼接完整'],
                  'lastVideoSeconds': timeline[-1]['视频结束秒'] if timeline else None})
for name, expected_name in [('score-horizontal', 'horizontal-truth.png'),
                            ('score-playhead', 'horizontal-truth.png'),
                            ('score-vertical-continuous', 'vertical-truth.png')]:
    result = subprocess.run([str(binary), '--compare-score-images', str(artifacts / f'{name}-result.png'), str(truth / expected_name)], capture_output=True, text=True)
    (reports / f'{name}-content-acceptance.log').write_text(result.stdout + result.stderr)
    items.append({'name': f'{name}-content', 'status': 'PASS' if result.returncode == 0 else 'FAIL', 'metrics': result.stdout.strip(), 'error': result.stderr.strip()})
(reports / 'artifact-validation.json').write_text(json.dumps(items, ensure_ascii=False, indent=2) + '\n')
for item in items:
    print(item['status'], item['name'], item.get('metrics', ''), 'pages=' + str(item.get('pdfPages', '')))
print('ARTIFACTS total=', len(items), 'pass=', sum(item['status'] == 'PASS' for item in items))
sys.exit(1 if any(item['status'] == 'FAIL' for item in items) else 0)

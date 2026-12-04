import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import { jsPDF } from 'jspdf';

test('a completed order from PostgreSQL exports a PDF with the recorded verdict', async () => {
    const record = JSON.parse(await readFile(process.env.SOURCEJET_FIXTURE, 'utf8'));
    assert.equal(record.status, 'completed');
    const html = await readFile(new URL('../../importer_room.html', import.meta.url), 'utf8');
    const source = [...html.matchAll(/<script(?:\s[^>]*)?>([\s\S]*?)<\/script>/g)]
        .map(match => match[1])
        .find(script => script.includes('async function generateEnterprisePDF'));
    assert.ok(source);
    let bytes;
    let filename;
    const win = {
        supabase: { createClient: () => ({}) },
        jspdf: { jsPDF: function (...args) {
            const pdf = new jsPDF(...args);
            pdf.save = name => {
                filename = name;
                bytes = pdf.output();
            };
            return pdf;
        } }
    };
    const run = new Function('window', 'localStorage', 'alert', source +
        '\nreturn async record => { inspectionRecord = record; currentInspectionId = record.id; await generateEnterprisePDF({innerHTML:"Download"}); };');
    await run(win, { getItem: () => null }, message => assert.fail(message))(record);
    assert.match(bytes, /^%PDF-/);
    assert.match(bytes.trimEnd(), /%%EOF$/);
    assert.ok(bytes.includes('Fixture Factory'.toUpperCase()));
    assert.ok(bytes.includes('Verdict: PASS'));
    assert.ok(!bytes.includes('[ PASS ]'));
    assert.equal(filename, 'SourceJet-Report-' + record.id.slice(0, 8) + '.pdf');
});

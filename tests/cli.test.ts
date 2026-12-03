import { execSync } from 'child_process';
import path from 'path';

const ytPath = path.resolve(__dirname, '..', 'yt'); // script principal

test('executa sem argumentos e mostra ajuda', () => {
  const output = execSync(`${ytPath} --help`).toString();
  expect(output).toMatch(/Usage:/);
});
import { execSync } from 'child_process';
const lib = path.resolve(__dirname, '../lib/functions.sh');

function run(...args:string[]){
  return execSync(`bash ${lib} ${args.join(' ')}`).toString();
}

test('version_gt true',()=>{expect(run('version_gt','1.2.3','1.2.2')).toBe('0\n');});

test('version_gt false',()=>{expect(run('version_gt','1.0.0','1.0.1')).toBe('1\n');});

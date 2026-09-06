import importlib.util
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch
spec=importlib.util.spec_from_file_location('wizard',Path(__file__).resolve().parents[2]/'lib/buzz-deploy/wizard.py');w=importlib.util.module_from_spec(spec);spec.loader.exec_module(w)
class WizardTests(unittest.TestCase):
 def setUp(self):
  self.tmp=tempfile.TemporaryDirectory();self.root=Path(self.tmp.name)/'repo';self.root.mkdir();self.state=self.root/'.buzz-deploy';self.env=self.root/'deploy/compose/.env';self.env.parent.mkdir(parents=True)
  self.patch=patch.dict(os.environ,{'STATE_DIR':str(self.state)});self.patch.start()
 def tearDown(self):self.patch.stop();self.tmp.cleanup()
 def test_validation(self):
  for bad in ('0','65536','3x'):
   with self.assertRaises(ValueError):w.port(bad)
  for bad in ('localhost','https://host.com','127.0.0.1','-bad.example.com'):
   with self.assertRaises(ValueError):w.domain(bad)
  with self.assertRaises(ValueError):w.owner('nsec-secret')
 def test_cancel_resume_private_state(self):
  with patch('sys.stdin.isatty',return_value=True),patch('builtins.input',side_effect=['a'*64,'quit']):self.assertEqual(w.run(self.root),0)
  saved=w.load(self.state/'onboarding.json');self.assertEqual(saved['step'],1);self.assertEqual(saved['answers']['owner'],'a'*64);self.assertEqual((self.state/'onboarding.json').stat().st_mode & 0o777,0o600)
 def test_no_launch_without_consent_and_changed_config(self):
  calls=[]
  def invoke(root,args):
   calls.append(args)
   if args[0]=='init':self.env.write_text('private-generated-secret')
   return True
  with patch('sys.stdin.isatty',return_value=True),patch('builtins.input',side_effect=['a'*64,'local','3000','yes','no']),patch.object(w,'invoke',side_effect=invoke):self.assertEqual(w.run(self.root),0)
  self.assertEqual([a[0] for a in calls],['init','doctor']);self.assertEqual(w.run(self.root,True),0)
  self.assertNotIn('private-generated-secret',(self.state/'onboarding.json').read_text())
  self.env.write_text('changed');self.assertEqual(w.run(self.root,True),3)
 def test_failed_validation_not_ready(self):
  with patch('sys.stdin.isatty',return_value=True),patch('builtins.input',side_effect=['a'*64,'local','3000','yes']),patch.object(w,'invoke',return_value=False):self.assertEqual(w.run(self.root),1)
  self.assertEqual(w.run(self.root,True),3)
 def test_public_decline_does_not_apply(self):
  with patch('sys.stdin.isatty',return_value=True),patch('builtins.input',side_effect=['a'*64,'public-tls','3000','buzz.example.com','80','443','no']),patch.object(w,'invoke') as run:self.assertEqual(w.run(self.root),0);run.assert_not_called()
 def test_corrupt_state_preserved(self):
  self.state.mkdir();p=self.state/'onboarding.json';p.write_text('{bad')
  with self.assertRaises(ValueError):w.load(p)
  self.assertEqual(p.read_text(),'{bad')
 def test_real_native_init_with_wizard(self):
  original=Path(__file__).resolve().parents[2]
  for name in ('lib','deploy'):shutil.copytree(original/name,self.root/name,dirs_exist_ok=True)
  shutil.copy2(original/'buzz-deploy',self.root/'buzz-deploy')
  with patch.dict(os.environ,{'REPO_ROOT':str(self.root)}),patch('sys.stdin.isatty',return_value=True),patch('builtins.input',side_effect=['a'*64,'local','3301','yes','no']):self.assertEqual(w.run(self.root),0)
  self.assertIn('BUZZ_HTTP_PORT=3301',self.env.read_text());self.assertEqual(self.env.stat().st_mode & 0o777,0o600)
if __name__=='__main__':unittest.main()

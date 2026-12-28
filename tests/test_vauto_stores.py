"""Each store feed only matches its own vAuto report subject."""
import importlib.util
import os
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location('importer', os.path.join(ROOT, 'scripts', 'import-vauto-email.py'))
importer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(importer)


def matches(code, subject):
    return bool(importer.STORE_BY_CODE[code]['subject'].search(subject.strip()))


class StoreSubjects(unittest.TestCase):
    def test_cdjr_matches_only_cdjr(self):
        self.assertTrue(matches('cdjr-va', 'AI Inventory Feed - Bayside Chrysler Dodge Jeep RAM - PDF'))
        self.assertFalse(matches('cdjr-va', 'AI Inventory Feed - Ford - Bayside Ford - PDF'))
        self.assertFalse(matches('cdjr-va', 'AI Inventory Feed - Ford - Bayside Ford - Excel'))

    def test_ford_matches_only_ford(self):
        self.assertTrue(matches('ford', 'AI Inventory Feed - Ford - Bayside Ford - PDF'))
        self.assertTrue(matches('ford', 'AI Inventory Feed - Ford - Bayside Ford - Excel'))
        self.assertFalse(matches('ford', 'AI Inventory Feed - Bayside Chrysler Dodge Jeep RAM - PDF'))

    def test_store_outputs_are_separate(self):
        cdjr = importer.STORE_BY_CODE['cdjr-va']
        ford = importer.STORE_BY_CODE['ford']
        self.assertTrue(cdjr['inventory'].endswith('data/inventory.json'))
        self.assertTrue(cdjr['state'].endswith('data/vauto-import-state.json'))
        self.assertTrue(cdjr['thumbs'].endswith('assets/thumbs'))
        self.assertTrue(ford['inventory'].endswith('data/inventory-ford.json'))
        self.assertTrue(ford['state'].endswith('data/vauto-import-state-ford.json'))
        self.assertTrue(ford['thumbs'].endswith('assets/thumbs/ford'))
        self.assertEqual(ford['photo_prefix'], 'assets/thumbs/ford')
        self.assertEqual(len({s['inventory'] for s in importer.STORES}), len(importer.STORES))
        self.assertEqual(len({s['state'] for s in importer.STORES}), len(importer.STORES))


if __name__ == '__main__':
    unittest.main()

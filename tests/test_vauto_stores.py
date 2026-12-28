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

    def test_prince_frederick_matches_only_pf(self):
        pf = 'AI Inventory Feed - PF - Bayside Pre-Owned Prince Frederick - PDF'
        self.assertTrue(matches('prince-frederick', pf))
        self.assertFalse(matches('prince-frederick', 'AI Inventory Feed - Ford - Bayside Ford - PDF'))
        self.assertFalse(matches('prince-frederick', 'AI Inventory Feed - Bayside Chrysler Dodge Jeep RAM - PDF'))
        self.assertFalse(matches('ford', pf))
        self.assertFalse(matches('cdjr-va', pf))

    def test_prince_frederick_outputs(self):
        pf = importer.STORE_BY_CODE['prince-frederick']
        self.assertTrue(pf['inventory'].endswith('data/inventory-prince-frederick.json'))
        self.assertTrue(pf['state'].endswith('data/vauto-import-state-prince-frederick.json'))
        self.assertTrue(pf['thumbs'].endswith('assets/thumbs/prince-frederick'))
        self.assertEqual(pf['photo_prefix'], 'assets/thumbs/prince-frederick')

    def test_cdjr_md_matches_only_cdjr_md(self):
        md = 'AI Inventory Feed - CDJR MD - Bayside Chrysler Dodge Jeep Ram Annapolis - PDF'
        folded = 'AI Inventory Feed - CDJR MD - Bayside Chrysler Dodge Jeep Ram\r\n Annapolis - PDF'
        self.assertTrue(matches('cdjr-md', md))
        self.assertTrue(matches('cdjr-md', folded))
        self.assertFalse(matches('cdjr-md', 'AI Inventory Feed - Bayside Chrysler Dodge Jeep RAM - PDF'))
        self.assertFalse(matches('cdjr-md', 'AI Inventory Feed - Ford - Bayside Ford - PDF'))
        self.assertFalse(matches('cdjr-md', 'AI Inventory Feed - PF - Bayside Pre-Owned Prince Frederick - PDF'))
        for other in ('cdjr-va', 'ford', 'prince-frederick'):
            self.assertFalse(matches(other, md))
            self.assertFalse(matches(other, folded))

    def test_cdjr_md_outputs(self):
        md = importer.STORE_BY_CODE['cdjr-md']
        self.assertTrue(md['inventory'].endswith('data/inventory-cdjr-md.json'))
        self.assertTrue(md['state'].endswith('data/vauto-import-state-cdjr-md.json'))
        self.assertTrue(md['thumbs'].endswith('assets/thumbs/cdjr-md'))
        self.assertEqual(md['photo_prefix'], 'assets/thumbs/cdjr-md')

    def test_kia_matches_only_kia(self):
        kia = 'AI Inventory Feed - KIA - Kia of Waldorf - PDF'
        self.assertTrue(matches('kia', kia))
        self.assertFalse(matches('kia', 'AI Inventory Feed - Bayside Chrysler Dodge Jeep RAM - PDF'))
        self.assertFalse(matches('kia', 'AI Inventory Feed - Ford - Bayside Ford - PDF'))
        self.assertFalse(matches('kia', 'AI Inventory Feed - PF - Bayside Pre-Owned Prince Frederick - PDF'))
        self.assertFalse(matches('kia', 'AI Inventory Feed - CDJR MD - Bayside Chrysler Dodge Jeep Ram Annapolis - PDF'))
        for other in ('cdjr-va', 'ford', 'prince-frederick', 'cdjr-md'):
            self.assertFalse(matches(other, kia))

    def test_kia_outputs(self):
        kia = importer.STORE_BY_CODE['kia']
        self.assertTrue(kia['inventory'].endswith('data/inventory-kia.json'))
        self.assertTrue(kia['state'].endswith('data/vauto-import-state-kia.json'))
        self.assertTrue(kia['thumbs'].endswith('assets/thumbs/kia'))
        self.assertEqual(kia['photo_prefix'], 'assets/thumbs/kia')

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

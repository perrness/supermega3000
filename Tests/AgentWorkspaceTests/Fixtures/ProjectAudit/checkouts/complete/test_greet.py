import unittest

from greet import greeting


class GreetingTest(unittest.TestCase):
    def test_normalizes_whitespace(self):
        self.assertEqual(greeting(" Ada "), "Hello, Ada")
        self.assertEqual(greeting(" "), "Hello, world")

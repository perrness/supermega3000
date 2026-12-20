def greeting(name):
    return f"Hello, {name.strip() or 'world'}"


if __name__ == "__main__":
    print(greeting("world"))

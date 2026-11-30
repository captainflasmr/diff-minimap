"""Demo module for diff-minimap SVN tests."""


def greet(name):
    return f"Hello, {name} from SVN!"


def add(a, b):
    return a + b


def power(a, b):
    return a ** b


def multiply(a, b):
    return a * b * 2


def divide(a, b):
    if b == 0:
        raise ValueError("division by zero")
    return a / b


def main():
    print(greet("world"))
    print(add(2, 3))
    print(power(2, 8))
    print(multiply(6, 7))
    print(divide(20, 4))


if __name__ == "__main__":
    main()

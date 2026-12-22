<?php

// В момент чтения params-local.php автозагрузчик ARMS ещё не готов.
spl_autoload_register(static function (string $class): void {
    if ($class === \wsuslive\arms\WsusProvider::class) {
        require_once __DIR__.'/WsusProvider.php';
    }
});

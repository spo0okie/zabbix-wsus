<?php
// Изолированный запуск с настоящими классами ARMS, без загрузки SQL-дампа.
$root = realpath(getenv('ARMS_ROOT') ?: __DIR__.'/../../../../arms');
require_once $root.'/vendor/autoload.php';
require_once $root.'/vendor/yiisoft/yii2/Yii.php';
require_once __DIR__.'/../../integrations/arms/autoload.php';
$_SERVER['SCRIPT_NAME'] = '/index.php';
$_SERVER['REQUEST_URI'] = '/';
new yii\web\Application([
    'id' => 'wsus-test', 'basePath' => $root, 'timeZone' => 'Europe/Moscow',
    'components' => [
        'request' => ['scriptFile' => $root.'/web/index.php', 'cookieValidationKey' => 'test'],
        'user' => ['identityClass' => app\models\Users::class, 'enableSession' => false],
    ],
]);

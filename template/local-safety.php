<?php
/**
 * Plugin Name: Local copy safety
 * Description: Added by clone.sh. Stops this copy from emailing real people.
 */
add_filter( 'pre_wp_mail', '__return_true', PHP_INT_MAX );
add_filter( 'pre_option_blog_public', '__return_zero' );
add_action( 'admin_notices', function () {
	echo '<div class="notice notice-info"><p><strong>LOCAL COPY.</strong> Emails, scheduled tasks and internet access are off.</p></div>';
} );
